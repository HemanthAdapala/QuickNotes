import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/controllers/account_controller.dart';
import 'package:quick_notes/controllers/backup_restore_controller.dart';
import 'package:quick_notes/models/current_user.dart';
import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/identity_link_result.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/reminder_mode.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/repositories/user_identity_repository.dart';
import 'package:quick_notes/repositories/user_repository.dart';
import 'package:quick_notes/services/android_reminder_scheduler.dart';
import 'package:quick_notes/services/authentication_service.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/backup_result.dart';
import 'package:quick_notes/services/backup/backup_storage_adapter.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/restore_result.dart';
import 'package:quick_notes/services/clock_service.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/notification_action_handler.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/task_engine.dart';
import 'package:quick_notes/services/user_identity_service.dart';

/// In-memory Android notification/AlarmManager MethodChannel harness.
class _MockAndroidPlatformHarness {
  final Map<int, Map<String, dynamic>> alarmManagerTriggers = {};
  final Map<int, Map<String, dynamic>> scheduledNotificationsCache = {};

  Future<dynamic> handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'initialize':
        return true;
      case 'getNotificationAppLaunchDetails':
        return <String, dynamic>{'notificationLaunchedApp': false};
      case 'createNotificationChannel':
      case 'deleteNotificationChannel':
        return null;
      case 'getNotificationChannels':
      case 'getActiveNotifications':
        return const <Map<String, dynamic>>[];
      case 'areNotificationsEnabled':
      case 'canScheduleExactNotifications':
        return true;
      case 'zonedSchedule':
        final args = Map<String, dynamic>.from(call.arguments as Map);
        final id = args['id'] as int;
        final entry = <String, dynamic>{
          'id': id,
          'title': args['title'],
          'body': args['body'],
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
            .map((item) => Map<String, dynamic>.from(item))
            .toList();
      default:
        return null;
    }
  }
}

/// SharedPreferencesStorePlatform spy that runs a hook when a target key is removed.
class _OnRemoveHookSharedPreferencesStore
    extends SharedPreferencesStorePlatform {
  final SharedPreferencesStorePlatform _delegate;
  final String targetKey;
  final Future<void> Function() onTargetRemove;
  bool _triggered = false;

  _OnRemoveHookSharedPreferencesStore({
    required SharedPreferencesStorePlatform delegate,
    required this.targetKey,
    required this.onTargetRemove,
  }) : _delegate = delegate;

  @override
  Future<bool> clear() => _delegate.clear();

  @override
  Future<Map<String, Object>> getAll() => _delegate.getAll();

  @override
  Future<bool> remove(String key) async {
    if (!_triggered && (key == targetKey || key == 'flutter.$targetKey')) {
      _triggered = true;
      await onTargetRemove();
    }
    return _delegate.remove(key);
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      _delegate.setValue(valueType, key, value);
}

/// BackupEngine wrapper that runs a hook right after Stage 1 safety snapshot creation.
class _PostSnapshotHookBackupEngine extends BackupEngine {
  final Future<void> Function()? onAfterSnapshot;

  _PostSnapshotHookBackupEngine({
    required super.foldersRepo,
    required super.notesRepo,
    required super.tasksRepo,
    required super.sessionManager,
    required super.dbService,
    this.onAfterSnapshot,
  });

  @override
  Future<BackupResult> createBackup({
    Directory? customBackupDir,
    Directory? customDocumentsDir,
    BackupMode mode = BackupMode.manual,
  }) async {
    final res = await super.createBackup(
      customBackupDir: customBackupDir,
      customDocumentsDir: customDocumentsDir,
      mode: mode,
    );
    if (onAfterSnapshot != null) {
      await onAfterSnapshot!();
    }
    return res;
  }
}

/// Fake AuthenticationService returning deterministic Google sign-in success.
class _FakeAuthenticationService implements AuthenticationService {
  final CurrentUser _googleUser;

  _FakeAuthenticationService(this._googleUser);

  @override
  Future<AuthResult> signInWithGoogle() async {
    return AuthResult.success(user: _googleUser);
  }

  @override
  Future<void> signOut() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// UserIdentityService wrapper that pauses inside linkGoogleIdentityToActiveUser.
class _CompleterUserIdentityService implements UserIdentityService {
  final Completer<void> started = Completer<void>();
  final Completer<void> proceed = Completer<void>();

  @override
  Future<IdentityLinkResult> linkGoogleIdentityToActiveUser({
    required String activeUserId,
    required String googleId,
    String? email,
    String? displayName,
    String? photoUrl,
  }) async {
    if (!started.isCompleted) {
      started.complete();
    }
    await proceed.future;
    return UserIdentityService().linkGoogleIdentityToActiveUser(
      activeUserId: activeUserId,
      googleId: googleId,
      email: email,
      displayName: displayName,
      photoUrl: photoUrl,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Minimal BackupStorageAdapter fake for BackupRestoreController construction.
class _FakeBackupStorageAdapter implements BackupStorageAdapter {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const pathProviderChannel =
      MethodChannel('plugins.flutter.io/path_provider');
  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  const userA = 'usr_gate4_p31_a';
  const userB = 'usr_gate4_p31_b';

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

  Future<void> initSession(
    String userId, {
    SessionType sessionType = SessionType.offline,
  }) async {
    final session = SessionManager();
    await session.init();
    await session.saveSession(
      userId: userId,
      sessionType: sessionType,
    );
  }

  Folder buildFolder({
    required String id,
    required String userId,
    String name = 'Folder',
    String? parentId,
  }) {
    final now = DateTime.now().toUtc();
    return Folder(
      id: id,
      userId: userId,
      name: name,
      parentId: parentId,
      createdAt: now.subtract(const Duration(hours: 4)),
      updatedAt: now.subtract(const Duration(hours: 2)),
    );
  }

  Note buildNote({
    required String id,
    required String userId,
    String title = 'Note Title',
    String content = 'Note Content',
    String? folderId,
    List<Map<String, dynamic>> attachments = const [],
  }) {
    final now = DateTime.now().toUtc();
    return Note(
      id: id,
      userId: userId,
      title: title,
      content: content,
      tags: const [],
      folderId: folderId,
      attachments: attachments,
      createdAt: now.subtract(const Duration(hours: 4)),
      updatedAt: now.subtract(const Duration(hours: 2)),
      colorValue: 0xFFFFFFFF,
    );
  }

  TaskItem buildTask({
    required String id,
    required int notificationId,
    required String userId,
    String title = 'Task Title',
    String description = 'Task Description',
    TaskStatus status = TaskStatus.scheduled,
    bool reminderEnabled = true,
    DateTime? reminderTime,
  }) {
    final now = DateTime.now().toUtc();
    final targetReminder = reminderTime ?? now.add(const Duration(hours: 2));
    return TaskItem(
      id: id,
      userId: userId,
      title: title,
      description: description,
      dueDate: targetReminder,
      priority: 'High',
      status: status,
      completed: false,
      createdAt: now.subtract(const Duration(hours: 3)),
      updatedAt: now.subtract(const Duration(hours: 1)),
      reminderEnabled: reminderEnabled,
      reminderMode: ReminderMode.alarm,
      reminderTime: reminderEnabled ? targetReminder : null,
      notificationId: notificationId,
    );
  }

  Map<String, dynamic> buildOutboxRow({
    required String id,
    required String operationId,
    required String userId,
    String entityType = 'note',
    String entityId = 'entity_1',
  }) {
    return {
      'id': id,
      'operationId': operationId,
      'userId': userId,
      'entityType': entityType,
      'entityId': entityId,
      'operation': 'upsert',
      'payload': jsonEncode({'id': entityId}),
      'localVersion': 1,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'attemptCount': 0,
      'status': 'pending',
    };
  }

  Future<void> seedFolders(List<Folder> folders) async {
    final db = await DatabaseService.instance.database;
    for (final folder in folders) {
      await db.insert(
        'folders',
        folder.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<void> seedNotes(List<Note> notes) async {
    final db = await DatabaseService.instance.database;
    for (final note in notes) {
      await db.insert(
        'notes',
        note.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<void> seedTasks(List<TaskItem> tasks) async {
    final db = await DatabaseService.instance.database;
    for (final task in tasks) {
      await db.insert(
        'tasks',
        task.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<void> seedOutbox(List<Map<String, dynamic>> rows) async {
    final db = await DatabaseService.instance.database;
    for (final row in rows) {
      await db.insert(
        'sync_outbox',
        row,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<List<Map<String, dynamic>>> queryUserRows(
    String table,
    String userId,
  ) async {
    final db = await DatabaseService.instance.database;
    return db.query(
      table,
      where: 'userId = ?',
      whereArgs: [userId],
      orderBy: table == 'sync_outbox' ? 'id ASC' : 'id ASC',
    );
  }

  BackupEngine createBackupEngine({
    Future<void> Function()? onAfterSnapshot,
  }) {
    final dbService = DatabaseService.instance;
    if (onAfterSnapshot != null) {
      return _PostSnapshotHookBackupEngine(
        foldersRepo: SqliteFoldersRepository(dbService: dbService),
        notesRepo: SqliteNotesRepository(dbService: dbService),
        tasksRepo: SqliteTasksRepository(dbService: dbService),
        sessionManager: SessionManager(),
        dbService: dbService,
        onAfterSnapshot: onAfterSnapshot,
      );
    }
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
    BackupEngine? backupEngine,
  }) {
    return RestoreEngine(
      dbService: DatabaseService.instance,
      sessionManager: SessionManager(),
      backupEngine: backupEngine ?? createBackupEngine(),
      notificationIdAllocator: notificationIdAllocator,
      forcePostCommitVerificationFailure: forcePostCommitVerificationFailure,
    );
  }

  Future<String> createBackupForUser(
    String userId, {
    List<Folder> folders = const [],
    List<Note> notes = const [],
    List<TaskItem> tasks = const [],
    bool clearUserDataAfterBackup = true,
  }) async {
    await initSession(userId);
    if (folders.isNotEmpty) await seedFolders(folders);
    if (notes.isNotEmpty) await seedNotes(notes);
    if (tasks.isNotEmpty) await seedTasks(tasks);

    final result = await createBackupEngine().createBackup(
      customBackupDir: tempBackupDir,
      customDocumentsDir: tempDocsDir,
    );
    expect(result.success, isTrue, reason: result.error?.toString());

    if (clearUserDataAfterBackup) {
      final db = await DatabaseService.instance.database;
      await db.delete('tasks', where: 'userId = ?', whereArgs: [userId]);
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);
      await db.delete('folders', where: 'userId = ?', whereArgs: [userId]);
      await db.delete('sync_outbox', where: 'userId = ?', whereArgs: [userId]);
    }
    return result.filePath!;
  }

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempTestDir =
        Directory.systemTemp.createTempSync('qnb_gate4_p31_test_');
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
    NotificationActionHandler.customDocumentsDirOverride = tempDocsDir;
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

  group('G4-06 Cross-User Restore Isolation', () {
    test(
        '1. Folder ID collision across User A and User B -> fails with databaseRestoreFailed and preserves User A folder row',
        () async {
      final userAFolder =
          buildFolder(id: 'f_collide', userId: userA, name: 'User A Folder');
      final backupPath = await createBackupForUser(
        userB,
        folders: [
          buildFolder(id: 'f_collide', userId: userB, name: 'User B Backup'),
        ],
      );

      await seedFolders([userAFolder]);
      await initSession(userB);

      final result = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isFalse);
      expect(result.error?.type, RestoreErrorType.databaseRestoreFailed);
      final userAFolders = await queryUserRows('folders', userA);
      expect(userAFolders.length, 1);
      expect(userAFolders.single['name'], 'User A Folder');
      expect(userAFolders.single['userId'], userA);
      expect(await queryUserRows('folders', userB), isEmpty);
    });

    test(
        '2. Note ID collision across User A and User B -> fails with databaseRestoreFailed and preserves User A note row',
        () async {
      final userANote = buildNote(
        id: 'n_collide',
        userId: userA,
        title: 'User A Secret',
        content: 'Intact Content',
      );
      final backupPath = await createBackupForUser(
        userB,
        notes: [
          buildNote(
            id: 'n_collide',
            userId: userB,
            title: 'User B Overwrite Attempt',
          ),
        ],
      );

      await seedNotes([userANote]);
      await initSession(userB);

      final result = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isFalse);
      expect(result.error?.type, RestoreErrorType.databaseRestoreFailed);
      final userANotes = await queryUserRows('notes', userA);
      expect(userANotes.length, 1);
      expect(userANotes.single['title'], 'User A Secret');
      expect(userANotes.single['content'], 'Intact Content');
      expect(await queryUserRows('notes', userB), isEmpty);
    });

    test(
        '3. Task ID collision across User A and User B -> fails with databaseRestoreFailed and preserves User A task row',
        () async {
      final userATask = buildTask(
        id: 't_collide',
        notificationId: 101,
        userId: userA,
        title: 'User A Task',
      );
      final backupPath = await createBackupForUser(
        userB,
        tasks: [
          buildTask(
            id: 't_collide',
            notificationId: 202,
            userId: userB,
            title: 'User B Colliding Task',
          ),
        ],
      );

      await seedTasks([userATask]);
      await initSession(userB);

      final result = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isFalse);
      expect(result.error?.type, RestoreErrorType.databaseRestoreFailed);
      final userATasks = await queryUserRows('tasks', userA);
      expect(userATasks.length, 1);
      expect(userATasks.single['title'], 'User A Task');
      expect(userATasks.single['notificationId'], 101);
      expect(await queryUserRows('tasks', userB), isEmpty);
    });

    test(
        '4. Multiple simultaneous collisions (folder + note + task) -> fails closed and preserves both User A and User B original records',
        () async {
      final userAFolder =
          buildFolder(id: 'f_multi', userId: userA, name: 'A Folder');
      final userANote = buildNote(
          id: 'n_multi', userId: userA, title: 'A Note', folderId: 'f_multi');
      final userATask = buildTask(
          id: 't_multi', notificationId: 111, userId: userA, title: 'A Task');

      final userBOrigFolder =
          buildFolder(id: 'f_b_orig', userId: userB, name: 'B Orig Folder');
      final userBOrigNote = buildNote(
          id: 'n_b_orig',
          userId: userB,
          title: 'B Orig Note',
          folderId: 'f_b_orig');
      final userBOrigTask = buildTask(
          id: 't_b_orig',
          notificationId: 222,
          userId: userB,
          title: 'B Orig Task');

      final backupPath = await createBackupForUser(
        userB,
        folders: [
          buildFolder(id: 'f_multi', userId: userB, name: 'B Collide Folder'),
        ],
        notes: [
          buildNote(
              id: 'n_multi',
              userId: userB,
              title: 'B Collide Note',
              folderId: 'f_multi'),
        ],
        tasks: [
          buildTask(
              id: 't_multi',
              notificationId: 333,
              userId: userB,
              title: 'B Collide Task'),
        ],
      );

      await seedFolders([userAFolder, userBOrigFolder]);
      await seedNotes([userANote, userBOrigNote]);
      await seedTasks([userATask, userBOrigTask]);
      await initSession(userB);

      final result = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isFalse);
      expect(result.error?.type, RestoreErrorType.databaseRestoreFailed);

      expect((await queryUserRows('folders', userA)).single['name'], 'A Folder');
      expect((await queryUserRows('notes', userA)).single['title'], 'A Note');
      expect((await queryUserRows('tasks', userA)).single['title'], 'A Task');

      expect((await queryUserRows('folders', userB)).single['name'],
          'B Orig Folder');
      expect(
          (await queryUserRows('notes', userB)).single['title'], 'B Orig Note');
      expect(
          (await queryUserRows('tasks', userB)).single['title'], 'B Orig Task');
    });

    test(
        '5. Cross-user sync_outbox.id collision during _rollbackRestore -> fails closed (rollbackFailed) and preserves User A outbox row',
        () async {
      final backupPath = await createBackupForUser(
        userB,
        notes: [buildNote(id: 'n_b_restore', userId: userB, title: 'Restored')],
      );

      await seedOutbox([
        buildOutboxRow(
          id: 'outbox_id_collide',
          operationId: 'op_b_orig',
          userId: userB,
          entityId: 'n_b_orig',
        ),
      ]);
      await initSession(userB);

      final baseStore = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance =
          _OnRemoveHookSharedPreferencesStore(
        delegate: baseStore,
        targetKey: 'sync_cursor_$userB',
        onTargetRemove: () async {
          await seedOutbox([
            buildOutboxRow(
              id: 'outbox_id_collide',
              operationId: 'op_a_concurrent',
              userId: userA,
              entityId: 'n_a_entity',
            ),
          ]);
        },
      );

      try {
        final result = await createRestoreEngine(
          forcePostCommitVerificationFailure: () => true,
        ).restoreFromBackup(
          backupFilePath: backupPath,
          customDocumentsDir: tempDocsDir,
        );

        expect(result.success, isFalse);
        expect(result.error?.type, RestoreErrorType.rollbackFailed);

        final userAOutbox = await queryUserRows('sync_outbox', userA);
        expect(userAOutbox.length, 1);
        expect(userAOutbox.single['id'], 'outbox_id_collide');
        expect(userAOutbox.single['operationId'], 'op_a_concurrent');
        expect(userAOutbox.single['entityId'], 'n_a_entity');
      } finally {
        SharedPreferencesStorePlatform.instance = baseStore;
      }
    });

    test(
        '6. Cross-user sync_outbox.operationId collision during _rollbackRestore -> fails closed (rollbackFailed) and preserves User A outbox row',
        () async {
      final backupPath = await createBackupForUser(
        userB,
        notes: [buildNote(id: 'n_b_restore_op', userId: userB)],
      );

      await seedOutbox([
        buildOutboxRow(
          id: 'outbox_b_row',
          operationId: 'op_id_collide',
          userId: userB,
          entityId: 'n_b_orig',
        ),
      ]);
      await initSession(userB);

      final baseStore = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance =
          _OnRemoveHookSharedPreferencesStore(
        delegate: baseStore,
        targetKey: 'sync_cursor_$userB',
        onTargetRemove: () async {
          await seedOutbox([
            buildOutboxRow(
              id: 'outbox_a_row',
              operationId: 'op_id_collide',
              userId: userA,
              entityId: 'n_a_entity',
            ),
          ]);
        },
      );

      try {
        final result = await createRestoreEngine(
          forcePostCommitVerificationFailure: () => true,
        ).restoreFromBackup(
          backupFilePath: backupPath,
          customDocumentsDir: tempDocsDir,
        );

        expect(result.success, isFalse);
        expect(result.error?.type, RestoreErrorType.rollbackFailed);

        final userAOutbox = await queryUserRows('sync_outbox', userA);
        expect(userAOutbox.length, 1);
        expect(userAOutbox.single['id'], 'outbox_a_row');
        expect(userAOutbox.single['operationId'], 'op_id_collide');
        expect(userAOutbox.single['entityId'], 'n_a_entity');
      } finally {
        SharedPreferencesStorePlatform.instance = baseStore;
      }
    });

    test(
        '7. Active user existing records are replaced cleanly when no cross-user collision exists while User A records remain untouched',
        () async {
      final userAFolder =
          buildFolder(id: 'f_a_keep', userId: userA, name: 'A Keep');
      final userANote =
          buildNote(id: 'n_a_keep', userId: userA, title: 'A Note Keep');
      final userATask = buildTask(
          id: 't_a_keep', notificationId: 105, userId: userA, title: 'A Task');
      final userAOutbox = buildOutboxRow(
        id: 'ob_a_keep',
        operationId: 'op_a_keep',
        userId: userA,
      );

      final backupPath = await createBackupForUser(
        userB,
        folders: [
          buildFolder(id: 'f_b_new', userId: userB, name: 'B Restored Folder')
        ],
        notes: [
          buildNote(
              id: 'n_b_new',
              userId: userB,
              title: 'B Restored Note',
              folderId: 'f_b_new')
        ],
        tasks: [
          buildTask(
              id: 't_b_new',
              notificationId: 205,
              userId: userB,
              title: 'B Restored Task')
        ],
      );

      await seedFolders([
        userAFolder,
        buildFolder(id: 'f_b_old', userId: userB, name: 'B Old Folder'),
      ]);
      await seedNotes([
        userANote,
        buildNote(id: 'n_b_old', userId: userB, title: 'B Old Note'),
      ]);
      await seedTasks([
        userATask,
        buildTask(
            id: 't_b_old',
            notificationId: 204,
            userId: userB,
            title: 'B Old Task'),
      ]);
      await seedOutbox([
        userAOutbox,
        buildOutboxRow(
          id: 'ob_b_old',
          operationId: 'op_b_old',
          userId: userB,
        ),
      ]);

      await initSession(userB);
      final result = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isTrue, reason: result.error?.toString());
      expect((await queryUserRows('folders', userB)).map((r) => r['id']),
          ['f_b_new']);
      expect((await queryUserRows('notes', userB)).map((r) => r['id']),
          ['n_b_new']);
      expect((await queryUserRows('tasks', userB)).map((r) => r['id']),
          ['t_b_new']);
      expect(await queryUserRows('sync_outbox', userB), isEmpty);

      expect((await queryUserRows('folders', userA)).single['name'], 'A Keep');
      expect(
          (await queryUserRows('notes', userA)).single['title'], 'A Note Keep');
      expect((await queryUserRows('tasks', userA)).single['title'], 'A Task');
      expect((await queryUserRows('sync_outbox', userA)).single['id'],
          'ob_a_keep');
    });

    test(
        '8. Other users records (folders, notes, tasks, sync_outbox) remain unchanged after User B restore and after User B rollback',
        () async {
      final userAFolder =
          buildFolder(id: 'f_a_8', userId: userA, name: 'A Folder 8');
      final userANote =
          buildNote(id: 'n_a_8', userId: userA, title: 'A Note 8');
      final userATask = buildTask(
          id: 't_a_8', notificationId: 108, userId: userA, title: 'A Task 8');
      final userAOutbox = buildOutboxRow(
          id: 'ob_a_8', operationId: 'op_a_8', userId: userA, entityId: 'n_a_8');

      final backupPath = await createBackupForUser(
        userB,
        folders: [
          buildFolder(id: 'f_b_8_new', userId: userB, name: 'B New 8')
        ],
        notes: [buildNote(id: 'n_b_8_new', userId: userB, title: 'B New 8')],
        tasks: [
          buildTask(
              id: 't_b_8_new',
              notificationId: 208,
              userId: userB,
              title: 'B New 8')
        ],
      );

      await seedFolders([
        userAFolder,
        buildFolder(id: 'f_b_8_old', userId: userB, name: 'B Old 8'),
      ]);
      await seedNotes([
        userANote,
        buildNote(id: 'n_b_8_old', userId: userB, title: 'B Old 8'),
      ]);
      await seedTasks([
        userATask,
        buildTask(
            id: 't_b_8_old',
            notificationId: 207,
            userId: userB,
            title: 'B Old 8'),
      ]);
      await seedOutbox([
        userAOutbox,
        buildOutboxRow(
            id: 'ob_b_8_old',
            operationId: 'op_b_8_old',
            userId: userB,
            entityId: 'n_b_8_old'),
      ]);

      // Phase 1: Successful restore for User B
      await initSession(userB);
      final restoreOk = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreOk.success, isTrue);
      expect((await queryUserRows('folders', userA)).single['name'], 'A Folder 8');
      expect((await queryUserRows('notes', userA)).single['title'], 'A Note 8');
      expect((await queryUserRows('tasks', userA)).single['title'], 'A Task 8');
      expect(
          (await queryUserRows('sync_outbox', userA)).single['id'], 'ob_a_8');

      // Phase 2: Failed verification + rollback for User B
      final rollbackResult = await createRestoreEngine(
        forcePostCommitVerificationFailure: () => true,
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(rollbackResult.success, isFalse);
      expect(rollbackResult.rolledBack, isTrue);

      expect((await queryUserRows('folders', userA)).single['name'], 'A Folder 8');
      expect((await queryUserRows('notes', userA)).single['title'], 'A Note 8');
      expect((await queryUserRows('tasks', userA)).single['title'], 'A Task 8');
      expect(
          (await queryUserRows('sync_outbox', userA)).single['id'], 'ob_a_8');
    });

    test(
        '9. Rollback after collision preserves both users original data and cleans recovery journal and attachments cleanly',
        () async {
      final attachmentsDir = Directory(p.join(tempDocsDir.path, 'attachments'))
        ..createSync(recursive: true);
      final origAttachment =
          File(p.join(attachmentsDir.path, 'user_b_orig.txt'))
            ..writeAsStringSync('user-b-original-attachment');

      final userANote =
          buildNote(id: 'n_collide_9', userId: userA, title: 'User A Intact');
      final userBOrigNote = buildNote(
        id: 'n_b_orig_9',
        userId: userB,
        title: 'User B Original',
        attachments: [
          {'path': origAttachment.path, 'type': 'file'}
        ],
      );

      final backupPath = await createBackupForUser(
        userB,
        notes: [
          buildNote(id: 'n_collide_9', userId: userB, title: 'Colliding Note'),
        ],
      );

      await seedNotes([userANote, userBOrigNote]);
      await initSession(userB);

      final result = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isFalse);
      expect(result.error?.type, RestoreErrorType.databaseRestoreFailed);
      expect((await queryUserRows('notes', userA)).single['title'],
          'User A Intact');
      expect((await queryUserRows('notes', userB)).single['title'],
          'User B Original');
      expect(origAttachment.existsSync(), isTrue);
      expect(origAttachment.readAsStringSync(), 'user-b-original-attachment');

      final journalFile = File(
        RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userB),
      );
      expect(journalFile.existsSync(), isFalse);

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(RestoreEngine.recoveryPendingFlagKey(userB)),
        isNull,
      );

      final leftoverWorkspaces = tempDocsDir
          .listSync()
          .whereType<Directory>()
          .where((d) =>
              p.basename(d.path).startsWith('restore_workspace_') ||
              p.basename(d.path).startsWith('attachments_backup_'));
      expect(leftoverWorkspaces, isEmpty);
    });

    test(
        '10. Rollback after partial insertion failure (notificationIdAllocator throwing on 2nd task) rolls back User B transaction and preserves User A rows',
        () async {
      final userATask = buildTask(
        id: 't_a_10',
        notificationId: 110,
        userId: userA,
        title: 'User A Task 10',
      );
      final userBOrigTask = buildTask(
        id: 't_b_orig_10',
        notificationId: 210,
        userId: userB,
        title: 'User B Original Task 10',
      );

      final backupPath = await createBackupForUser(
        userB,
        tasks: [
          buildTask(
              id: 't_b_new_1',
              notificationId: 301,
              userId: userB,
              title: 'Task 1'),
          buildTask(
              id: 't_b_new_2',
              notificationId: 302,
              userId: userB,
              title: 'Task 2'),
        ],
      );

      await seedTasks([userATask, userBOrigTask]);
      await initSession(userB);

      var allocationCalls = 0;
      final result = await createRestoreEngine(
        notificationIdAllocator: (usedIds) {
          allocationCalls++;
          if (allocationCalls == 2) {
            throw StateError('Simulated allocator failure on 2nd task');
          }
          var candidate = 500 + allocationCalls;
          while (usedIds.contains(candidate)) {
            candidate++;
          }
          return candidate;
        },
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isFalse);
      expect(result.error?.type, RestoreErrorType.databaseRestoreFailed);
      expect(
          (await queryUserRows('tasks', userA)).single['title'], 'User A Task 10');
      final userBTasks = await queryUserRows('tasks', userB);
      expect(userBTasks.length, 1);
      expect(userBTasks.single['id'], 't_b_orig_10');
    });

    test(
        '11. Active account change before Stage 3 transaction commit -> aborts cleanly (databaseRestoreFailed) without mutating SQLite',
        () async {
      final userANote =
          buildNote(id: 'n_a_11', userId: userA, title: 'User A Note 11');
      final userBOrigNote =
          buildNote(id: 'n_b_orig_11', userId: userB, title: 'User B Orig 11');

      final backupPath = await createBackupForUser(
        userB,
        notes: [
          buildNote(
              id: 'n_b_restored_11',
              userId: userB,
              title: 'User B Restored 11')
        ],
      );

      await seedNotes([userANote, userBOrigNote]);
      await initSession(userB);

      final switchingBackupEngine = createBackupEngine(
        onAfterSnapshot: () async {
          await SessionManager().saveSession(
            userId: userA,
            sessionType: SessionType.offline,
          );
        },
      );

      final result = await createRestoreEngine(
        backupEngine: switchingBackupEngine,
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isFalse);
      expect(result.error?.type, RestoreErrorType.databaseRestoreFailed);
      expect(
          (await queryUserRows('notes', userA)).single['title'], 'User A Note 11');
      expect((await queryUserRows('notes', userB)).single['title'],
          'User B Orig 11');
    });

    test(
        '12. AccountController.signInWithGoogle() during active BackupOperationLock (manual_restore) returns error and does not mutate session or link account; succeeds after lock release',
        () async {
      await initSession(userB);
      final db = await DatabaseService.instance.database;
      final nowIso = DateTime.now().toUtc().toIso8601String();
      await db.insert(
        'users',
        {
          'id': userB,
          'isOffline': 1,
          'createdAt': nowIso,
          'updatedAt': nowIso,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await UserRepository().hydrateActiveUser(
        userId: userB,
        sessionType: SessionType.offline,
      );

      final identityRepo = SqliteUserIdentityRepository();
      final accountController = AccountController(
        authService: _FakeAuthenticationService(
          CurrentUser(
            id: 'google_sub_12',
            email: 'userb12@example.com',
            displayName: 'User B 12',
            sessionType: SessionType.google,
            isOffline: false,
            createdAt: DateTime.utc(2026, 1, 1),
          ),
        ),
        identityRepository: identityRepo,
        sessionManager: SessionManager(),
        backupLock: BackupOperationLock(),
        customDocumentsDir: tempDocsDir,
      );

      final lockAcquired = await BackupOperationLock().acquire(
        operation: 'manual_restore',
        userId: userB,
      );
      expect(lockAcquired, isTrue);

      final blockedResult = await accountController.signInWithGoogle();
      expect(blockedResult.isError, isTrue);
      expect(SessionManager().activeUserId, userB);
      expect(SessionManager().activeSessionType, SessionType.offline);
      expect(await identityRepo.findIdentityForUser(userB, 'google'), isNull);

      await BackupOperationLock().release();

      final successResult = await accountController.signInWithGoogle();
      expect(successResult.isSuccess, isTrue);
      expect(SessionManager().activeUserId, userB);
      expect(SessionManager().activeSessionType, SessionType.google);
      final linked = await identityRepo.findIdentityForUser(userB, 'google');
      expect(linked, isNotNull);
      expect(linked!.providerUserId, 'google_sub_12');
      expect(BackupOperationLock().isLocked, isFalse);

      accountController.dispose();
    });

    test(
        '13. Concurrent restore / account-switch locking (BackupOperationLock mutual exclusion between AccountController.signInWithGoogle() and BackupRestoreController.restoreBackup())',
        () async {
      final backupPath = await createBackupForUser(
        userB,
        notes: [buildNote(id: 'n_b_13', userId: userB, title: 'Restored 13')],
      );
      await initSession(userB);
      final db = await DatabaseService.instance.database;
      final nowIso = DateTime.now().toUtc().toIso8601String();
      await db.insert(
        'users',
        {
          'id': userB,
          'isOffline': 1,
          'createdAt': nowIso,
          'updatedAt': nowIso,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await UserRepository().hydrateActiveUser(
        userId: userB,
        sessionType: SessionType.offline,
      );

      // Part A: BackupRestoreController.restoreBackup() holds lock -> signInWithGoogle() is blocked
      final snapshotStarted = Completer<void>();
      final allowRestoreProceed = Completer<void>();
      final pausingBackupEngine = createBackupEngine(
        onAfterSnapshot: () async {
          if (!snapshotStarted.isCompleted) snapshotStarted.complete();
          await allowRestoreProceed.future;
        },
      );
      final restoreController = BackupRestoreController(
        backupEngine: pausingBackupEngine,
        restoreEngine: createRestoreEngine(backupEngine: pausingBackupEngine),
        storageAdapter: _FakeBackupStorageAdapter(),
        sessionManager: SessionManager(),
        backupLock: BackupOperationLock(),
      );

      final accountControllerA = AccountController(
        authService: _FakeAuthenticationService(
          CurrentUser(
            id: 'google_sub_13a',
            email: 'userb13a@example.com',
            displayName: 'User B 13A',
            sessionType: SessionType.google,
            isOffline: false,
            createdAt: DateTime.utc(2026, 1, 1),
          ),
        ),
        sessionManager: SessionManager(),
        backupLock: BackupOperationLock(),
        customDocumentsDir: tempDocsDir,
      );

      final restoreFuture = restoreController.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      await snapshotStarted.future;

      final signInDuringRestore = await accountControllerA.signInWithGoogle();
      expect(signInDuringRestore.isError, isTrue);
      expect(SessionManager().activeSessionType, SessionType.offline);

      allowRestoreProceed.complete();
      final restoreResult = await restoreFuture;
      expect(restoreResult?.success, isTrue);
      expect(BackupOperationLock().isLocked, isFalse);

      // Part B: AccountController.signInWithGoogle() holds lock -> restoreBackup() is blocked
      final completerIdentityService = _CompleterUserIdentityService();
      final accountControllerB = AccountController(
        authService: _FakeAuthenticationService(
          CurrentUser(
            id: 'google_sub_13b',
            email: 'userb13b@example.com',
            displayName: 'User B 13B',
            sessionType: SessionType.google,
            isOffline: false,
            createdAt: DateTime.utc(2026, 1, 1),
          ),
        ),
        userIdentityService: completerIdentityService,
        sessionManager: SessionManager(),
        backupLock: BackupOperationLock(),
        customDocumentsDir: tempDocsDir,
      );

      final signInFuture = accountControllerB.signInWithGoogle();
      await completerIdentityService.started.future;

      final blockedRestore = await restoreController.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(blockedRestore, isNull);
      expect(restoreController.errorMessage, contains('currently in progress'));

      completerIdentityService.proceed.complete();
      final signInDone = await signInFuture;
      expect(signInDone.isSuccess, isTrue);
      expect(BackupOperationLock().isLocked, isFalse);

      restoreController.dispose();
      accountControllerA.dispose();
      accountControllerB.dispose();
    });

    test(
        '14. Existing Gate 4 recovery behaviour (recovery journal committed stage, TaskEngine.initialize() cleans up and reconciles unique non-zero notificationIds) remains intact',
        () async {
      final now = DateTime.now().toUtc();
      final backupPath = await createBackupForUser(
        userB,
        tasks: [
          buildTask(
            id: 't_g4_1',
            notificationId: 0,
            userId: userB,
            title: 'Gate 4 Task 1',
            reminderTime: now.add(const Duration(hours: 2)),
          ),
          buildTask(
            id: 't_g4_2',
            notificationId: 0,
            userId: userB,
            title: 'Gate 4 Task 2',
            reminderTime: now.add(const Duration(hours: 3)),
          ),
        ],
      );

      await initSession(userB);

      String? observedJournalStage;
      final journalFile = File(
        RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userB),
      );
      final baseStore = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance =
          _OnRemoveHookSharedPreferencesStore(
        delegate: baseStore,
        targetKey: 'sync_cursor_$userB',
        onTargetRemove: () async {
          if (journalFile.existsSync()) {
            final parsed =
                jsonDecode(journalFile.readAsStringSync()) as Map<String, dynamic>;
            observedJournalStage = parsed['stage'] as String?;
          }
        },
      );

      try {
        final restoreResult = await createRestoreEngine().restoreFromBackup(
          backupFilePath: backupPath,
          customDocumentsDir: tempDocsDir,
        );
        expect(restoreResult.success, isTrue);
        expect(observedJournalStage, 'committing');
        expect(journalFile.existsSync(), isTrue);
        final committedPayload =
            jsonDecode(journalFile.readAsStringSync()) as Map<String, dynamic>;
        expect(committedPayload['stage'], 'committed');
      } finally {
        SharedPreferencesStorePlatform.instance = baseStore;
      }

      // Simulate post-commit crash recovery: write 'committed' journal & pending flag,
      // and reset a task's notificationId to 0 so TaskEngine.initialize() reconciles it.
      journalFile.parent.createSync(recursive: true);
      journalFile.writeAsStringSync(jsonEncode({
        'version': 1,
        'userId': userB,
        'stage': 'committed',
        'oldBaseNotificationIds': <int>[999],
        'oldAllAssociatedIds': <int>[999],
        'createdAt': now.toIso8601String(),
      }));
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(RestoreEngine.recoveryPendingFlagKey(userB), true);

      final db = await DatabaseService.instance.database;
      await db.update(
        'tasks',
        {'notificationId': 0},
        where: 'id = ?',
        whereArgs: ['t_g4_1'],
      );

      final taskEngine = TaskEngine(
        repository: SqliteTasksRepository(dbService: DatabaseService.instance),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
        backupLock: BackupOperationLock(),
        customDocumentsDir: tempDocsDir,
      );
      await taskEngine.initialize();

      expect(journalFile.existsSync(), isFalse);
      await prefs.reload();
      expect(prefs.getBool(RestoreEngine.recoveryPendingFlagKey(userB)), isNull);

      final reconciledTasks = await queryUserRows('tasks', userB);
      expect(reconciledTasks.length, 2);
      final nids = reconciledTasks
          .map((row) => (row['notificationId'] as num).toInt())
          .toList();
      expect(nids.every((id) => id > 0), isTrue);
      expect(nids.toSet().length, 2);

      taskEngine.dispose();
    });
  });
}
