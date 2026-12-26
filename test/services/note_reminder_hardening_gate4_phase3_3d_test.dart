import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:timezone/timezone.dart' as tz;

import 'package:quick_notes/controllers/account_controller.dart';
import 'package:quick_notes/models/current_user.dart';
import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/notification_payload.dart';
import 'package:quick_notes/models/notification_type.dart';
import 'package:quick_notes/models/reminder_mode.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_engine_state.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/providers/notes_provider.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/repositories/user_repository.dart';
import 'package:quick_notes/services/android_reminder_scheduler.dart';
import 'package:quick_notes/services/authentication_service.dart';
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
  bool throwOnZonedSchedule = false;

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
        if (throwOnZonedSchedule) {
          throw PlatformException(
            code: 'schedule_failed',
            message: 'Simulated zonedSchedule failure',
          );
        }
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

class _FakeAuthService implements AuthenticationService {
  @override
  GoogleSignIn get googleSignIn => GoogleSignIn.instance;

  @override
  GoogleSignInAccount? get currentAccount => null;

  @override
  Future<void> ensureInitialized({
    String? clientId,
    String? serverClientId,
  }) async {}

  @override
  Future<void> signOut() async {}

  @override
  Future<AuthResult> signInWithGoogle() async => AuthResult.cancelled();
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

  const userA = 'usr_gate4_p3_3d_a';
  const userB = 'usr_gate4_p3_3d_b';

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
    Future<bool> Function()? postCommitReconcile,
    Future<bool> Function()? rollbackTaskReconcile,
  }) {
    return RestoreEngine(
      dbService: DatabaseService.instance,
      sessionManager: SessionManager(),
      backupEngine: createBackupEngine(),
      forcePostCommitVerificationFailure: forcePostCommitVerificationFailure,
      noteReminderReconciler: noteReminderReconciler ?? createNoteReconciler(),
      noteIdStore: createNoteIdStore(),
      postCommitReconcile: postCommitReconcile,
      rollbackTaskReconcile: rollbackTaskReconcile,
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
    tempTestDir = Directory.systemTemp.createTempSync('qnb_gate4_p3_3d_test_');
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
        return 1;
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

  group('Gate 4 Phase 3.3D — Focused Hardening & Missing Assertions', () {
    test(
      '1. NotesProvider.updateNote reuses existing NoteNotificationIdStore ID across reminder updates and preserves mapping when cleared',
      () async {
        await initSession(userA);
        final noteIdStore = createNoteIdStore();
        final provider = NotesProvider(
          noteIdStore: noteIdStore,
          noteReconciler: createNoteReconciler(),
        );
        await provider.loadNotes();

        final t1 = DateTime.now().toUtc().add(const Duration(hours: 2));
        final note = buildNote(
          id: 'note_reuse_1',
          title: 'Initial Title',
          reminderTime: t1,
        );
        await seedNotesInSqlite([note]);
        await provider.loadNotes();

        // Trigger initial reminder update via updateNote
        final t2 = DateTime.now().toUtc().add(const Duration(hours: 4));
        await provider.updateNote(note.copyWith(reminderTime: t2));
        final firstId = await noteIdStore.getExistingId(
          userId: userA,
          noteId: 'note_reuse_1',
        );
        expect(firstId, isNotNull);
        expect(
          firstId,
          inInclusiveRange(
            NoteNotificationIdStore.minNoteId,
            NoteNotificationIdStore.maxNoteId,
          ),
        );
        expect(harness.scheduledNotificationsCache.containsKey(firstId), isTrue);

        // Update reminder time again -> must reuse exact same ID
        final t3 = DateTime.now().toUtc().add(const Duration(hours: 6));
        await provider.updateNote(note.copyWith(reminderTime: t3));
        final secondId = await noteIdStore.getExistingId(
          userId: userA,
          noteId: 'note_reuse_1',
        );
        expect(secondId, equals(firstId));
        expect(harness.scheduledNotificationsCache.containsKey(firstId), isTrue);

        // Clear reminder -> alarm is cancelled, but mapping is preserved in store
        await provider.updateNote(note.copyWith(clearReminder: true));
        expect(harness.scheduledNotificationsCache.containsKey(firstId), isFalse);
        final preservedId = await noteIdStore.getExistingId(
          userId: userA,
          noteId: 'note_reuse_1',
        );
        expect(preservedId, equals(firstId));

        provider.dispose();
      },
    );

    test(
      '2. Permission-denied reconciliation returns permissionDenied safely without inexact fallback and cancels stale alarms',
      () async {
        await initSession(userA);
        final noteIdStore = createNoteIdStore();
        final staleNid = await noteIdStore.getOrAllocateId(
          userId: userA,
          noteId: 'stale_note',
        );
        final activeNote = buildNote(
          id: 'active_note',
          reminderTime: DateTime.now().toUtc().add(const Duration(hours: 2)),
        );
        await seedNotesInSqlite([activeNote]);

        // Seed a stale OS alarm in the harness
        harness.scheduledNotificationsCache[staleNid] = {
          'id': staleNid,
          'title': 'Stale Note',
          'body': 'Old',
          'payload': jsonEncode(
            NotificationPayload.note(
              noteId: 'stale_note',
              userId: userA,
              notificationId: staleNid,
            ).toJson(),
          ),
        };

        harness.exactAlarmsAllowed = false;
        harness.notificationsEnabled = false;
        harness.methodCalls.clear();

        final reconciler = createNoteReconciler();
        final status = await reconciler.reconcileWithOutcome();
        expect(status, equals(NoteReconcileStatus.permissionDenied));
        expect(reconciler.lastStatus, equals(NoteReconcileStatus.permissionDenied));

        // Stale alarm was cancelled
        expect(harness.scheduledNotificationsCache.containsKey(staleNid), isFalse);
        // No zonedSchedule (no inexact fallback) and no permission prompt calls
        expect(
          harness.methodCalls.where((m) => m.method == 'zonedSchedule'),
          isEmpty,
        );
        expect(
          harness.methodCalls.where((m) => m.method.startsWith('request')),
          isEmpty,
        );

        // reconcileForActiveUser returns true when permissionDenied (non-fatal)
        final ok = await reconciler.reconcileForActiveUser();
        expect(ok, isTrue);
      },
    );

    test(
      '3a. Conflicting global-lock reconciliation (held by manual_backup) fails closed',
      () async {
        await initSession(userA);
        final futureNote = buildNote(
          id: 'locked_reconcile_note',
          reminderTime: DateTime.now().toUtc().add(const Duration(hours: 2)),
        );
        await seedNotesInSqlite([futureNote]);

        final acquired = await BackupOperationLock().acquire(
          operation: 'manual_backup',
          userId: userA,
          allowInMemoryFallbackInTest: true,
        );
        expect(acquired, isTrue);

        final reconciler = createNoteReconciler();
        final status = await reconciler.reconcileWithOutcome();
        expect(status, equals(NoteReconcileStatus.blockedByLock));
        expect(await reconciler.reconcileForActiveUser(), isFalse);
        expect(harness.noteEntriesForUser(userA), isEmpty);

        await BackupOperationLock().release();
      },
    );

    test(
      '3b. NotesProvider mutations and loadNotes fail closed with lastError when manual_restore lock is held, while allowing isInRestoreCompletionCallback reentrantly',
      () async {
        await initSession(userA);
        final folder = buildFolder(id: 'folder_lock_1', name: 'Work');
        final existingNote = buildNote(
          id: 'note_lock_1',
          title: 'Original',
          reminderTime: DateTime.now().toUtc().add(const Duration(hours: 3)),
          folderId: folder.id,
        );
        final trashedNote = buildNote(
          id: 'note_lock_trash',
          title: 'Trashed',
          isDeleted: true,
        );
        await seedFoldersInSqlite([folder]);
        await seedNotesInSqlite([existingNote, trashedNote]);

        final provider = NotesProvider(
          noteIdStore: createNoteIdStore(),
          noteReconciler: createNoteReconciler(),
        );
        await provider.loadNotes();
        await provider.loadFolders();
        expect(provider.allActiveNotes.length, equals(1));
        expect(provider.trashNotes.length, equals(1));

        final acquired = await BackupOperationLock().acquire(
          operation: 'manual_restore',
          userId: userA,
          allowInMemoryFallbackInTest: true,
        );
        expect(acquired, isTrue);

        // 1. addNote fails closed
        await provider.addNote(
          title: 'Blocked Add',
          content: 'Body',
          colorIndex: 0,
          tags: const [],
          attachments: const [],
        );
        expect(provider.lastError, isNotNull);
        expect(
          (await SqliteNotesRepository().getNotes())
              .where((n) => n.title == 'Blocked Add'),
          isEmpty,
        );

        // 2. updateNote fails closed
        provider.clearError();
        await provider.updateNote(existingNote.copyWith(title: 'Blocked Update'));
        expect(provider.lastError, isNotNull);
        final afterUpdate =
            await SqliteNotesRepository().getNoteById(existingNote.id);
        expect(afterUpdate?.title, equals('Original'));

        // 3. trashNote fails closed
        provider.clearError();
        await provider.trashNote(existingNote.id);
        expect(provider.lastError, isNotNull);
        expect(
          (await SqliteNotesRepository().getNoteById(existingNote.id))
              ?.isDeleted,
          isFalse,
        );

        // 4. deleteNote fails closed
        provider.clearError();
        await provider.deleteNote(trashedNote.id);
        expect(provider.lastError, isNotNull);
        expect(
          await SqliteNotesRepository().getNoteById(trashedNote.id),
          isNotNull,
        );

        // 5. emptyTrash fails closed
        provider.clearError();
        await provider.emptyTrash();
        expect(provider.lastError, isNotNull);
        expect(await SqliteNotesRepository().getTrashNotes(), isNotEmpty);

        // 6. deleteFolder fails closed
        provider.clearError();
        final folderDeleted = await provider.deleteFolder(folder.id);
        expect(folderDeleted, isFalse);
        expect(provider.lastError, isNotNull);

        // 7. loadNotes fails closed
        provider.clearError();
        await provider.loadNotes();
        expect(provider.lastError, isNotNull);

        // 8. Inside runWithRestoreCompletionCallback, reentrant NotesProvider
        // operations succeed without lock error.
        await BackupOperationLock().runWithRestoreCompletionCallback(() async {
          expect(BackupOperationLock().isInRestoreCompletionCallback, isTrue);
          await provider.loadNotes();
          expect(provider.lastError, isNull);
          await provider.addNote(
            title: 'Reentrant Allowed',
            content: 'Allowed during restore completion',
            colorIndex: 0,
            tags: const [],
            attachments: const [],
          );
          expect(provider.lastError, isNull);
        });
        expect(
          (await SqliteNotesRepository().getNotes())
              .where((n) => n.title == 'Reentrant Allowed'),
          isNotEmpty,
        );

        await BackupOperationLock().release();
        provider.dispose();
      },
    );

    test(
      '4. Corrupt NoteNotificationIdStore JSON on disk recovers safely without crashing and allocates valid IDs in [2100000001..2147483647]',
      () async {
        final store = createNoteIdStore();
        final safeUser = NoteNotificationIdStore.sanitizeUserId(userA);
        final storeFile = File(
          p.join(tempDocsDir.path, 'note_notification_ids_$safeUser.json'),
        );
        storeFile.writeAsStringSync('{corrupt_json_not_valid:::', flush: true);

        final existing = await store.getExistingId(
          userId: userA,
          noteId: 'note_corrupt_test',
        );
        expect(existing, isNull);

        final allocated = await store.getOrAllocateId(
          userId: userA,
          noteId: 'note_corrupt_test',
        );
        expect(
          allocated,
          inInclusiveRange(
            NoteNotificationIdStore.minNoteId,
            NoteNotificationIdStore.maxNoteId,
          ),
        );

        // Verify valid JSON persisted afterwards
        final reloaded = jsonDecode(storeFile.readAsStringSync()) as Map;
        expect(reloaded['note_corrupt_test'], equals(allocated));
      },
    );

    test(
      '5. Live RestoreEngine.restoreFromBackup -> failing TaskEngine.initialize preserves recovery journal and recoveryPendingFlag until subsequent TaskEngine.initialize succeeds',
      () async {
        final futureTime = DateTime.now().toUtc().add(const Duration(hours: 4));
        final backupNote = buildNote(
          id: 'restore_handoff_note',
          title: 'Handoff Note',
          reminderTime: futureTime,
        );
        final backupPath = await createBackupForUser(
          userA,
          notes: [backupNote],
        );

        // Restore without postCommitReconcile so TaskEngine.initialize handles handoff
        final restoreResult = await createRestoreEngine().restoreFromBackup(
          backupFilePath: backupPath,
          customDocumentsDir: tempDocsDir,
        );
        expect(restoreResult.success, isTrue);

        final journalPath =
            RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userA);
        final journalFile = File(journalPath);
        final prefs = await SharedPreferences.getInstance();
        expect(journalFile.existsSync(), isTrue);
        expect(
          prefs.getBool(RestoreEngine.recoveryPendingFlagKey(userA)),
          isTrue,
        );

        // First TaskEngine.initialize() with failing NoteReminderReconciler
        harness.throwOnZonedSchedule = true;
        final engine1 = createTaskEngine();
        await engine1.initialize();
        expect(engine1.state, equals(TaskEngineState.ready));
        // Journal and recoveryPendingFlag MUST remain preserved!
        expect(journalFile.existsSync(), isTrue);
        expect(
          prefs.getBool(RestoreEngine.recoveryPendingFlagKey(userA)),
          isTrue,
        );
        engine1.dispose();

        // Subsequent TaskEngine.initialize() succeeds -> clears journal & flag
        harness.throwOnZonedSchedule = false;
        final engine2 = createTaskEngine();
        await engine2.initialize();
        expect(engine2.state, equals(TaskEngineState.ready));
        expect(journalFile.existsSync(), isFalse);
        expect(
          prefs.containsKey(RestoreEngine.recoveryPendingFlagKey(userA)),
          isFalse,
        );
        expect(harness.noteEntriesForUser(userA).length, equals(1));
        engine2.dispose();
      },
    );

    test(
      '6. Legacy note.id.hashCode coexistence without cancelling task alarms',
      () async {
        await initSession(userA);
        const taskNid = 424242;
        final futureTime = DateTime.now().toUtc().add(const Duration(hours: 3));
        final task = buildTask(
          id: 'task_coexist_1',
          notificationId: taskNid,
          reminderTime: futureTime,
        );
        final note = buildNote(
          id: 'note-uuid-legacy-coexist',
          reminderTime: futureTime,
        );
        await seedTasksInSqlite([task]);
        await seedNotesInSqlite([note]);

        // Pre-populate OS with a task alarm AND a legacy raw-UUID payload
        harness.scheduledNotificationsCache[taskNid] = {
          'id': taskNid,
          'title': task.title,
          'body': task.description,
          'payload': jsonEncode(
            NotificationPayload(
              type: NotificationType.task,
              userId: userA,
              taskId: task.id,
            ).toJson(),
          ),
        };
        const legacyHashId = 99887766;
        harness.scheduledNotificationsCache[legacyHashId] = {
          'id': legacyHashId,
          'title': 'Legacy Note',
          'body': 'Legacy',
          'payload': 'note-uuid-legacy-coexist',
        };

        final reconciler = createNoteReconciler();
        final status = await reconciler.reconcileWithOutcome(
          additionalCancelIds: [legacyHashId, taskNid],
        );
        expect(status, equals(NoteReconcileStatus.reconciled));

        // Task alarm MUST remain untouched even though taskNid was in additionalCancelIds
        expect(harness.scheduledNotificationsCache.containsKey(taskNid), isTrue);
        // Legacy hash ID was safely cancelled
        expect(
          harness.scheduledNotificationsCache.containsKey(legacyHashId),
          isFalse,
        );
        // New deterministic note alarm scheduled in note range
        final noteEntries = harness.noteEntriesForUser(userA);
        expect(noteEntries.length, equals(1));
        expect(
          noteEntries.first['id'],
          inInclusiveRange(
            NoteNotificationIdStore.minNoteId,
            NoteNotificationIdStore.maxNoteId,
          ),
        );
      },
    );

    test(
      '7. Recovery journal cleanup interruption: prefsPending==false with leftover journal/bak/tmp does not trigger false-positive RestoreRecoveryException',
      () async {
        await initSession(userA);
        final journalPath =
            RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userA);
        final journalFile = File(journalPath);
        final bakFile = File('$journalPath.bak');
        final tmpFile = File('$journalPath.tmp');

        final validJournal = jsonEncode({
          'version': 1,
          'userId': userA,
          'stage': 'committed',
          'oldBaseNotificationIds': <int>[],
          'oldAllAssociatedIds': <int>[],
          'oldNoteNotificationIds': <int>[],
          'safetySnapshotPath': '',
          'updatedAt': DateTime.now().toUtc().toIso8601String(),
        });
        journalFile.writeAsStringSync(validJournal, flush: true);
        bakFile.writeAsStringSync(validJournal, flush: true);
        tmpFile.writeAsStringSync(validJournal, flush: true);

        // Simulate crash AFTER prefs.remove(recoveryPendingFlagKey) but BEFORE disk delete
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(RestoreEngine.recoveryPendingFlagKey(userA));
        expect(
          prefs.getBool(RestoreEngine.recoveryPendingFlagKey(userA)),
          isNull,
        );

        final engine = createTaskEngine();
        await expectLater(engine.initialize(), completes);
        expect(engine.state, equals(TaskEngineState.ready));
        // Leftover files are cleaned up without throwing RestoreRecoveryException
        expect(journalFile.existsSync(), isFalse);
        expect(bakFile.existsSync(), isFalse);
        expect(tmpFile.existsSync(), isFalse);
        engine.dispose();
      },
    );

    test(
      '8. Headless restore reconciliation via postCommitReconcile reconciles both task and note reminders and clears recovery journal without UI mounted',
      () async {
        final futureTime = DateTime.now().toUtc().add(const Duration(hours: 5));
        final note = buildNote(
          id: 'headless_note_1',
          title: 'Headless Note',
          reminderTime: futureTime,
        );
        final task = buildTask(
          id: 'headless_task_1',
          notificationId: 555001,
          title: 'Headless Task',
          reminderTime: futureTime,
        );
        final backupPath = await createBackupForUser(
          userA,
          notes: [note],
          tasks: [task],
        );

        final taskEngine = createTaskEngine();
        await taskEngine.initialize();

        final noteReconciler = createNoteReconciler();
        final restoreEngine = createRestoreEngine(
          noteReminderReconciler: noteReconciler,
          postCommitReconcile: () async {
            await BackupOperationLock().runWithRestoreCompletionCallback(
              () async {
                await taskEngine.reloadFromRepository();
              },
            );
            return await noteReconciler.reconcileForActiveUser();
          },
        );

        final result = await restoreEngine.restoreFromBackup(
          backupFilePath: backupPath,
          customDocumentsDir: tempDocsDir,
        );
        expect(result.success, isTrue, reason: result.error?.message);

        // Both task and note reminders reconciled headlessly
        expect(harness.taskEntriesForUser(userA).length, equals(1));
        expect(harness.noteEntriesForUser(userA).length, equals(1));

        // Recovery journal and pending flag cleared
        final journalFile = File(
          RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userA),
        );
        final prefs = await SharedPreferences.getInstance();
        expect(journalFile.existsSync(), isFalse);
        expect(
          prefs.containsKey(RestoreEngine.recoveryPendingFlagKey(userA)),
          isFalse,
        );

        taskEngine.dispose();
      },
    );

    test(
      '9. Rollback reconciles both task and note reminders and surfaces RestoreErrorType.rollbackFailed if either fails',
      () async {
        final futureTime = DateTime.now().toUtc().add(const Duration(hours: 4));
        final backupNote = buildNote(
          id: 'backup_note_rb',
          title: 'Backup Note',
          reminderTime: futureTime,
        );
        final backupPath = await createBackupForUser(
          userA,
          notes: [backupNote],
        );

        // Seed original pre-restore state for userA
        final originalNote = buildNote(
          id: 'orig_note_rb',
          title: 'Original Note',
          reminderTime: futureTime,
        );
        await seedNotesInSqlite([originalNote]);

        // Case A: Both task & note rollback reconciliation succeed -> verificationFailed
        bool taskRollbackCalled = false;
        final engineOk = createRestoreEngine(
          forcePostCommitVerificationFailure: () => true,
          rollbackTaskReconcile: () async {
            taskRollbackCalled = true;
            return true;
          },
        );
        final resOk = await engineOk.restoreFromBackup(
          backupFilePath: backupPath,
          customDocumentsDir: tempDocsDir,
        );
        expect(resOk.success, isFalse);
        expect(resOk.error?.type, equals(RestoreErrorType.verificationFailed));
        expect(taskRollbackCalled, isTrue);
        final noteAlarms = harness.noteEntriesForUser(userA);
        expect(noteAlarms.length, equals(1));
        expect(
          NotificationPayload.tryDecode(noteAlarms.first['payload'] as String?)
              ?.targetNoteId,
          equals('orig_note_rb'),
        );

        // Case B: rollbackTaskReconcile returns false -> rollbackFailed
        final engineTaskFail = createRestoreEngine(
          forcePostCommitVerificationFailure: () => true,
          rollbackTaskReconcile: () async => false,
        );
        final resTaskFail = await engineTaskFail.restoreFromBackup(
          backupFilePath: backupPath,
          customDocumentsDir: tempDocsDir,
        );
        expect(resTaskFail.success, isFalse);
        expect(resTaskFail.error?.type, equals(RestoreErrorType.rollbackFailed));

        // Case C: noteReminderReconciler fails during rollback -> rollbackFailed
        harness.throwOnZonedSchedule = true;
        final engineNoteFail = createRestoreEngine(
          forcePostCommitVerificationFailure: () => true,
          rollbackTaskReconcile: () async => true,
        );
        final resNoteFail = await engineNoteFail.restoreFromBackup(
          backupFilePath: backupPath,
          customDocumentsDir: tempDocsDir,
        );
        expect(resNoteFail.success, isFalse);
        expect(resNoteFail.error?.type, equals(RestoreErrorType.rollbackFailed));
      },
    );

    test(
      '10. Account deletion cancels user note alarms and deletes only deleted user mapping file while preserving other users',
      () async {
        final store = createNoteIdStore();
        final nidA = await store.getOrAllocateId(
          userId: userA,
          noteId: 'note_del_a',
        );
        final nidB = await store.getOrAllocateId(
          userId: userB,
          noteId: 'note_keep_b',
        );

        final safeA = NoteNotificationIdStore.sanitizeUserId(userA);
        final safeB = NoteNotificationIdStore.sanitizeUserId(userB);
        final fileA = File(
          p.join(tempDocsDir.path, 'note_notification_ids_$safeA.json'),
        );
        final fileB = File(
          p.join(tempDocsDir.path, 'note_notification_ids_$safeB.json'),
        );
        expect(fileA.existsSync(), isTrue);
        expect(fileB.existsSync(), isTrue);

        // Seed OS alarms for both userA and userB
        harness.scheduledNotificationsCache[nidA] = {
          'id': nidA,
          'title': 'User A Note',
          'body': 'A',
          'payload': jsonEncode(
            NotificationPayload.note(
              noteId: 'note_del_a',
              userId: userA,
              notificationId: nidA,
            ).toJson(),
          ),
        };
        harness.scheduledNotificationsCache[nidB] = {
          'id': nidB,
          'title': 'User B Note',
          'body': 'B',
          'payload': jsonEncode(
            NotificationPayload.note(
              noteId: 'note_keep_b',
              userId: userB,
              notificationId: nidB,
            ).toJson(),
          ),
        };

        await initSession(userA);
        final userRepo = UserRepository();
        await userRepo.saveUser(
          CurrentUser(
            id: userA,
            email: 'usera@example.com',
            displayName: 'User A',
            sessionType: SessionType.offline,
            isOffline: true,
            createdAt: DateTime.now().toUtc(),
          ),
        );

        final accountController = AccountController(
          authService: _FakeAuthService(),
          sessionManager: SessionManager(),
          userRepository: userRepo,
          customDocumentsDir: tempDocsDir,
        );

        final deleteResult = await accountController.deleteCurrentAccount();
        expect(deleteResult.action, equals(AccountDeleteAction.deleted));

        // User A's alarm cancelled & mapping file deleted
        expect(harness.scheduledNotificationsCache.containsKey(nidA), isFalse);
        expect(fileA.existsSync(), isFalse);

        // User B's alarm & mapping file preserved
        expect(harness.scheduledNotificationsCache.containsKey(nidB), isTrue);
        expect(fileB.existsSync(), isTrue);
      },
    );

    test(
      '11. AndroidReminderScheduler.refreshLocalTimezone updates tz.local when offset/name differs and preserves exact scheduling semantics',
      () async {
        final scheduler = AndroidReminderScheduler();
        await scheduler.initialize();

        final now = DateTime.now();
        final mismatchedZone =
            now.timeZoneOffset == Duration.zero ? 'America/New_York' : 'UTC';
        tz.setLocalLocation(tz.getLocation(mismatchedZone));
        expect(tz.TZDateTime.now(tz.local).timeZoneOffset,
            isNot(equals(now.timeZoneOffset)));

        scheduler.refreshLocalTimezone(nowOverride: now);
        expect(
          tz.TZDateTime.now(tz.local).timeZoneOffset,
          equals(now.timeZoneOffset),
        );

        final scheduledAt = now.add(const Duration(hours: 2));
        final ok = await scheduler.scheduleNoteReminder(
          notificationId: NoteNotificationIdStore.minNoteId + 7,
          noteId: 'tz_note_1',
          userId: userA,
          title: 'TZ Note',
          body: 'Exact after refresh',
          scheduledDate: scheduledAt,
        );
        expect(ok, isTrue);

        final entry = harness
            .scheduledNotificationsCache[NoteNotificationIdStore.minNoteId + 7];
        expect(entry, isNotNull);
        expect(entry!['scheduleMode'], equals('exactAllowWhileIdle'));
      },
    );
  });
}
