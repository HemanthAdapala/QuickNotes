import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/controllers/backup_restore_controller.dart';
import 'package:quick_notes/controllers/first_run_recovery_controller.dart';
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
import 'package:quick_notes/services/android_reminder_scheduler.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_integrity.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/backup_storage_adapter.dart';
import 'package:quick_notes/services/backup/backup_validation_result.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/restore_result.dart';
import 'package:quick_notes/services/clock_service.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/notification_action_handler.dart';
import 'package:quick_notes/services/recovery/first_run_recovery_state.dart';
import 'package:quick_notes/services/recovery/local_data_detector.dart';
import 'package:quick_notes/services/recovery/recovery_completion_store.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/user_identity_service.dart';
import 'package:quick_notes/views/widgets/restore_confirmation_dialog.dart';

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

/// Fake BackupStorageAdapter that serves a local .qnb file on downloadBackup().
class _FakeDownloadBackupStorageAdapter implements BackupStorageAdapter {
  final File? sourceBackupFile;

  _FakeDownloadBackupStorageAdapter([this.sourceBackupFile]);

  @override
  Future<File> downloadBackup({
    required String remoteFileId,
    required File destinationLocalFile,
  }) async {
    final src = sourceBackupFile;
    if (src == null || !src.existsSync()) {
      throw StateError('No source backup file configured for downloadBackup');
    }
    if (!destinationLocalFile.parent.existsSync()) {
      destinationLocalFile.parent.createSync(recursive: true);
    }
    src.copySync(destinationLocalFile.path);
    return destinationLocalFile;
  }

  @override
  Future<List<RemoteBackupMetadata>> listBackups() async => const [];

  @override
  Future<void> deleteBackup(String remoteFileId) async {}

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

  const offlineUser = 'usr_gate4_p32_offline';
  const googleUser1 = 'usr_gate4_p32_google_1';
  const googleSub1 = 'google_sub_p32_1';
  const googleUser2 = 'usr_gate4_p32_google_2';
  const googleSub2 = 'google_sub_p32_2';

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

  Future<void> initGoogleSession({
    required String userId,
    required String googleId,
  }) async {
    await initSession(userId, sessionType: SessionType.google);
    final db = await DatabaseService.instance.database;
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await db.insert(
      'users',
      {
        'id': userId,
        'isOffline': 0,
        'createdAt': nowIso,
        'updatedAt': nowIso,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    final linkRes = await UserIdentityService().linkGoogleIdentityToActiveUser(
      activeUserId: userId,
      googleId: googleId,
      email: '$googleId@example.com',
      displayName: 'User $googleId',
    );
    expect(
      linkRes.status == IdentityLinkStatus.linked ||
          linkRes.status == IdentityLinkStatus.alreadyLinked,
      isTrue,
      reason: '${linkRes.status}: ${linkRes.errorMessage}',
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

  Future<List<Map<String, dynamic>>> queryUserRows(
    String table,
    String userId,
  ) async {
    final db = await DatabaseService.instance.database;
    return db.query(
      table,
      where: 'userId = ?',
      whereArgs: [userId],
      orderBy: 'id ASC',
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
    bool Function()? forcePostCommitVerificationFailure,
  }) {
    return RestoreEngine(
      dbService: DatabaseService.instance,
      sessionManager: SessionManager(),
      backupEngine: createBackupEngine(),
      forcePostCommitVerificationFailure: forcePostCommitVerificationFailure,
    );
  }

  BackupRestoreController createBackupRestoreController({
    BackupStorageAdapter? storageAdapter,
    RestoreEngine? restoreEngine,
  }) {
    return BackupRestoreController(
      backupEngine: createBackupEngine(),
      restoreEngine: restoreEngine ?? createRestoreEngine(),
      storageAdapter: storageAdapter ?? _FakeDownloadBackupStorageAdapter(),
      sessionManager: SessionManager(),
      backupLock: BackupOperationLock(),
    );
  }

  Future<String> createBackupForUser(
    String userId, {
    String? googleId,
    List<Folder> folders = const [],
    List<Note> notes = const [],
    List<TaskItem> tasks = const [],
    bool clearUserDataAfterBackup = true,
  }) async {
    if (googleId != null) {
      await initGoogleSession(userId: userId, googleId: googleId);
    } else {
      await initSession(userId, sessionType: SessionType.offline);
    }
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

  RemoteBackupMetadata buildSampleMetadata({
    bool requiresOfflineOverride = false,
    String providerUserIdHash = 'hash_abc',
  }) {
    return RemoteBackupMetadata(
      remoteFileId: 'remote_1',
      fileName: 'backup_1.qnb',
      fileSizeBytes: 2048,
      createdAt: DateTime.utc(2026, 4, 1, 12, 0),
      modifiedAt: DateTime.utc(2026, 4, 1, 12, 5),
      backupId: 'bkp_1',
      formatVersion: 1,
      databaseSchemaVersion: 18,
      appVersion: '1.1.0+2',
      noteCount: 3,
      folderCount: 1,
      taskCount: 2,
      attachmentCount: 1,
      providerUserIdHash: providerUserIdHash,
      sha256Checksum: 'sha_xyz',
      backupType: 'manual',
      requiresOfflineOverride: requiresOfflineOverride,
    );
  }

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  setUp(() async {
    tempTestDir =
        Directory.systemTemp.createTempSync('qnb_gate4_p32_test_');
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
      tempTestDir.deleteSync(recursive: true);
    }
  });

  // ── Group 1: Identity & Offline Override (Tests 1-8) ──────────────────────
  group('Group 1 — Identity & Offline Override', () {
    test(
      '1. RestoreEngine.restoreFromBackup() rejects offlineOverrideNeeded when forceOfflineOverride == false (returns identityMismatch, DB untouched)',
      () async {
        final offlineBackupPath = await createBackupForUser(
          offlineUser,
          notes: [
            buildNote(
              id: 'offline_note_1',
              userId: offlineUser,
              title: 'Offline Secret Note',
            ),
          ],
        );

        await initGoogleSession(userId: googleUser1, googleId: googleSub1);
        await seedNotes([
          buildNote(
            id: 'google_existing_note_1',
            userId: googleUser1,
            title: 'Google Existing Note',
          ),
        ]);

        final result = await createRestoreEngine().restoreFromBackup(
          backupFilePath: offlineBackupPath,
          customDocumentsDir: tempDocsDir,
        );

        expect(result.success, isFalse);
        expect(result.error?.type, RestoreErrorType.identityMismatch);
        expect(
          result.validationResult?.identityStatus,
          BackupIdentityStatus.offlineOverrideNeeded,
        );

        final googleNotes = await queryUserRows('notes', googleUser1);
        expect(googleNotes.map((r) => r['id']).toList(),
            ['google_existing_note_1']);
      },
    );

    test(
      '2. RestoreEngine.restoreFromBackup() allows offlineOverrideNeeded when forceOfflineOverride == true (restores data cleanly)',
      () async {
        final offlineBackupPath = await createBackupForUser(
          offlineUser,
          notes: [
            buildNote(
              id: 'offline_note_2',
              userId: offlineUser,
              title: 'Offline Restored Note',
            ),
          ],
        );

        await initGoogleSession(userId: googleUser1, googleId: googleSub1);
        await seedNotes([
          buildNote(
            id: 'google_existing_note_2',
            userId: googleUser1,
            title: 'Old Google Note',
          ),
        ]);

        final result = await createRestoreEngine().restoreFromBackup(
          backupFilePath: offlineBackupPath,
          customDocumentsDir: tempDocsDir,
          forceOfflineOverride: true,
        );

        expect(result.success, isTrue, reason: result.error?.toString());
        expect(
          result.validationResult?.identityStatus,
          BackupIdentityStatus.offlineOverrideNeeded,
        );

        final googleNotes = await queryUserRows('notes', googleUser1);
        expect(googleNotes.map((r) => r['id']).toList(), ['offline_note_2']);
        expect(googleNotes.first['title'], 'Offline Restored Note');
      },
    );

    test(
      '3. RestoreEngine.restoreFromBackup() still rejects BackupIdentityStatus.mismatch when forceOfflineOverride is false or true (Google-to-Google mismatch blocked)',
      () async {
        final googleBackup1Path = await createBackupForUser(
          googleUser1,
          googleId: googleSub1,
          notes: [
            buildNote(
              id: 'g1_note_3',
              userId: googleUser1,
              title: 'Google User 1 Note',
            ),
          ],
        );

        await initGoogleSession(userId: googleUser2, googleId: googleSub2);
        await seedNotes([
          buildNote(
            id: 'g2_existing_note_3',
            userId: googleUser2,
            title: 'Google User 2 Existing Note',
          ),
        ]);

        final resultFalse = await createRestoreEngine().restoreFromBackup(
          backupFilePath: googleBackup1Path,
          customDocumentsDir: tempDocsDir,
          forceOfflineOverride: false,
        );

        expect(resultFalse.success, isFalse);
        expect(
          resultFalse.validationResult?.identityStatus,
          BackupIdentityStatus.mismatch,
        );

        final resultTrue = await createRestoreEngine().restoreFromBackup(
          backupFilePath: googleBackup1Path,
          customDocumentsDir: tempDocsDir,
          forceOfflineOverride: true,
        );

        expect(resultTrue.success, isFalse);
        expect(
          resultTrue.validationResult?.identityStatus,
          BackupIdentityStatus.mismatch,
        );

        final g2Notes = await queryUserRows('notes', googleUser2);
        expect(g2Notes.map((r) => r['id']).toList(), ['g2_existing_note_3']);
      },
    );

    test(
      '4. RestoreEngine.restoreFromBackup() allows BackupIdentityStatus.match without forceOfflineOverride',
      () async {
        final googleBackup1Path = await createBackupForUser(
          googleUser1,
          googleId: googleSub1,
          notes: [
            buildNote(
              id: 'g1_note_4',
              userId: googleUser1,
              title: 'Matching Google Note',
            ),
          ],
        );

        await initGoogleSession(userId: googleUser1, googleId: googleSub1);

        final result = await createRestoreEngine().restoreFromBackup(
          backupFilePath: googleBackup1Path,
          customDocumentsDir: tempDocsDir,
        );

        expect(result.success, isTrue, reason: result.error?.toString());
        expect(
          result.validationResult?.identityStatus,
          BackupIdentityStatus.match,
        );

        final g1Notes = await queryUserRows('notes', googleUser1);
        expect(g1Notes.map((r) => r['id']).toList(), ['g1_note_4']);
      },
    );

    test(
      '5. BackupRestoreController.inspectLocalBackup() sets requiresOfflineOverride == true for offline backup under Google user, and false for matching Google backup',
      () async {
        final offlineBackupPath = await createBackupForUser(
          offlineUser,
          notes: [buildNote(id: 'off_5', userId: offlineUser)],
        );
        final googleBackupPath = await createBackupForUser(
          googleUser1,
          googleId: googleSub1,
          notes: [buildNote(id: 'ggl_5', userId: googleUser1)],
        );

        await initGoogleSession(userId: googleUser1, googleId: googleSub1);
        final controller = createBackupRestoreController();

        final offlineMeta =
            await controller.inspectLocalBackup(File(offlineBackupPath));
        expect(offlineMeta, isNotNull);
        expect(offlineMeta!.requiresOfflineOverride, isTrue);

        final googleMeta =
            await controller.inspectLocalBackup(File(googleBackupPath));
        expect(googleMeta, isNotNull);
        expect(googleMeta!.requiresOfflineOverride, isFalse);
      },
    );

    test(
      '6. BackupRestoreController.restoreLocalBackup() defaults forceOfflineOverride to false and blocks offline override unless explicitly passed true',
      () async {
        final offlineBackupPath = await createBackupForUser(
          offlineUser,
          notes: [
            buildNote(
              id: 'off_note_6',
              userId: offlineUser,
              title: 'Offline Note 6',
            ),
          ],
        );

        await initGoogleSession(userId: googleUser1, googleId: googleSub1);
        final controller = createBackupRestoreController();

        final blockedResult = await controller.restoreLocalBackup(
          localFile: File(offlineBackupPath),
          customDocumentsDir: tempDocsDir,
        );
        expect(blockedResult, isNotNull);
        expect(blockedResult!.success, isFalse);
        expect(blockedResult.error?.type, RestoreErrorType.identityMismatch);
        expect(
          blockedResult.validationResult?.identityStatus,
          BackupIdentityStatus.offlineOverrideNeeded,
        );
        expect(await queryUserRows('notes', googleUser1), isEmpty);

        final allowedResult = await controller.restoreLocalBackup(
          localFile: File(offlineBackupPath),
          customDocumentsDir: tempDocsDir,
          forceOfflineOverride: true,
        );
        expect(allowedResult, isNotNull);
        expect(allowedResult!.success, isTrue,
            reason: allowedResult.error?.toString());
        final restored = await queryUserRows('notes', googleUser1);
        expect(restored.map((r) => r['id']).toList(), ['off_note_6']);
      },
    );

    test(
      '7. FirstRunRecoveryController.restoreRecommendedBackup() defaults forceOfflineOverride to false and does not silently bypass offlineOverrideNeeded',
      () async {
        final offlineBackupPath = await createBackupForUser(
          offlineUser,
          notes: [
            buildNote(
              id: 'off_note_7',
              userId: offlineUser,
              title: 'Offline Note 7',
            ),
          ],
        );

        await initGoogleSession(userId: googleUser1, googleId: googleSub1);

        final metadata = buildSampleMetadata(requiresOfflineOverride: true);
        final controller = FirstRunRecoveryController(
          recoveryResult: FirstRunRecoveryResult.eligibleEmptyLocal(
            localSummary: const LocalDataSummary.empty(),
            recommendedBackup: metadata,
            eligibleBackups: [metadata],
          ),
          restoreEngine: createRestoreEngine(),
          storageAdapter:
              _FakeDownloadBackupStorageAdapter(File(offlineBackupPath)),
          completionStore: RecoveryCompletionStore(),
          backupLock: BackupOperationLock(),
          sessionManager: SessionManager(),
          customTempDir: tempTestDir,
          customDocumentsDir: tempDocsDir,
        );

        final ok = await controller.restoreRecommendedBackup();
        expect(ok, isFalse);
        expect(controller.hasFailed, isTrue);
        expect(controller.errorMessage, isNotNull);
        expect(await queryUserRows('notes', googleUser1), isEmpty);
      },
    );

    testWidgets(
      '8. RestoreConfirmationDialog gates Restore Backup behind offline override checkbox when requiresOfflineOverride == true and allows direct confirm when false',
      (tester) async {
        debugDefaultTargetPlatformOverride = null;
        bool? dialogResult;

        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Column(
                  children: [
                    ElevatedButton(
                      onPressed: () async {
                        dialogResult = await RestoreConfirmationDialog.show(
                          context,
                          remoteBackup: buildSampleMetadata(
                            requiresOfflineOverride: true,
                          ),
                          currentCounts: const {
                            'notes': 1,
                            'folders': 0,
                            'tasks': 0,
                            'attachments': 0,
                          },
                        );
                      },
                      child: const Text('Open Override Dialog'),
                    ),
                    ElevatedButton(
                      onPressed: () async {
                        dialogResult = await RestoreConfirmationDialog.show(
                          context,
                          remoteBackup: buildSampleMetadata(
                            requiresOfflineOverride: false,
                          ),
                          currentCounts: const {
                            'notes': 1,
                            'folders': 0,
                            'tasks': 0,
                            'attachments': 0,
                          },
                        );
                      },
                      child: const Text('Open Normal Dialog'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        // Case A: requiresOfflineOverride == true
        await tester.tap(find.text('Open Override Dialog'));
        await tester.pumpAndSettle();

        expect(find.byType(Checkbox), findsOneWidget);
        expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);

        // Tapping Restore Backup while unchecked must NOT pop(true).
        await tester.ensureVisible(find.text('Restore Backup'));
        await tester.tap(find.text('Restore Backup'), warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(dialogResult, isNull);
        expect(find.byType(RestoreConfirmationDialog), findsOneWidget);

        // Check the offline override confirmation checkbox, then tap Restore Backup.
        await tester.ensureVisible(find.byType(Checkbox));
        await tester.tap(find.byType(Checkbox));
        await tester.pumpAndSettle();
        expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue);

        await tester.ensureVisible(find.text('Restore Backup'));
        await tester.tap(find.text('Restore Backup'));
        await tester.pumpAndSettle();
        expect(dialogResult, isTrue);
        expect(find.byType(RestoreConfirmationDialog), findsNothing);

        // Case B: requiresOfflineOverride == false
        dialogResult = null;
        await tester.tap(find.text('Open Normal Dialog'));
        await tester.pumpAndSettle();

        expect(find.byType(Checkbox), findsNothing);
        await tester.ensureVisible(find.text('Restore Backup'));
        await tester.tap(find.text('Restore Backup'));
        await tester.pumpAndSettle();
        expect(dialogResult, isTrue);
      },
    );
  });

  // ── Group 2: Attachment Rollback Structure (Tests 9-17) ───────────────────
  group('Group 2 — Attachment Rollback Structure', () {
    test(
      '9. Preserving <docsDir>/photo.png and <docsDir>/images/photo.png with different bytes stores both in root/ and images/ without overwriting either',
      () {
        final rollbackDir = Directory(p.join(tempTestDir.path, 'rb_9'))
          ..createSync(recursive: true);
        final rootBytes = utf8.encode('root-photo-bytes-9');
        final imagesBytes = utf8.encode('images-photo-bytes-9-different');

        File(p.join(tempDocsDir.path, 'photo.png'))
            .writeAsBytesSync(rootBytes, flush: true);
        final imagesDir = Directory(p.join(tempDocsDir.path, 'images'))
          ..createSync(recursive: true);
        File(p.join(imagesDir.path, 'photo.png'))
            .writeAsBytesSync(imagesBytes, flush: true);

        RestoreEngine.preserveCurrentAttachmentsForTest(
          docsDir: tempDocsDir,
          rollbackDir: rollbackDir,
        );

        final savedRoot =
            File(p.join(rollbackDir.path, 'attachments', 'root', 'photo.png'));
        final savedImages = File(
            p.join(rollbackDir.path, 'attachments', 'images', 'photo.png'));
        expect(savedRoot.existsSync(), isTrue);
        expect(savedImages.existsSync(), isTrue);
        expect(savedRoot.readAsBytesSync(), rootBytes);
        expect(savedImages.readAsBytesSync(), imagesBytes);

        final manifestFile =
            File(p.join(rollbackDir.path, 'attachments_manifest.json'));
        final manifest =
            jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
        expect(manifest['root/photo.png'],
            BackupIntegrity.sha256Bytes(rootBytes));
        expect(manifest['images/photo.png'],
            BackupIntegrity.sha256Bytes(imagesBytes));
      },
    );

    test(
      '10. Restoring preserved attachments writes root/photo.png ONLY to <docsDir>/photo.png and images/photo.png ONLY to <docsDir>/images/photo.png with exact bytes/SHA-256',
      () {
        final rollbackDir = Directory(p.join(tempTestDir.path, 'rb_10'))
          ..createSync(recursive: true);
        final rootBytes = utf8.encode('root-exact-10');
        final imagesBytes = utf8.encode('images-exact-10-distinct');

        final rootFile = File(p.join(tempDocsDir.path, 'photo.png'))
          ..writeAsBytesSync(rootBytes, flush: true);
        final imagesFile =
            File(p.join(tempDocsDir.path, 'images', 'photo.png'))
              ..parent.createSync(recursive: true)
              ..writeAsBytesSync(imagesBytes, flush: true);

        RestoreEngine.preserveCurrentAttachmentsForTest(
          docsDir: tempDocsDir,
          rollbackDir: rollbackDir,
        );

        // Mutate both files before restoring.
        rootFile.writeAsBytesSync(utf8.encode('corrupted-root'), flush: true);
        imagesFile.writeAsBytesSync(utf8.encode('corrupted-images'), flush: true);

        RestoreEngine.restorePreservedAttachmentsForTest(
          docsDir: tempDocsDir,
          rollbackDir: rollbackDir,
          throwOnError: true,
        );

        expect(rootFile.readAsBytesSync(), rootBytes);
        expect(imagesFile.readAsBytesSync(), imagesBytes);
        expect(BackupIntegrity.sha256Bytes(rootFile.readAsBytesSync()),
            BackupIntegrity.sha256Bytes(rootBytes));
        expect(BackupIntegrity.sha256Bytes(imagesFile.readAsBytesSync()),
            BackupIntegrity.sha256Bytes(imagesBytes));
      },
    );

    test(
      '11. Preserving only <docsDir>/images/only_img.png does NOT create <docsDir>/only_img.png on restore',
      () {
        final rollbackDir = Directory(p.join(tempTestDir.path, 'rb_11'))
          ..createSync(recursive: true);
        final imgBytes = utf8.encode('only-images-bucket-11');

        final imgFile = File(p.join(tempDocsDir.path, 'images', 'only_img.png'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(imgBytes, flush: true);

        RestoreEngine.preserveCurrentAttachmentsForTest(
          docsDir: tempDocsDir,
          rollbackDir: rollbackDir,
        );
        imgFile.deleteSync();

        RestoreEngine.restorePreservedAttachmentsForTest(
          docsDir: tempDocsDir,
          rollbackDir: rollbackDir,
          throwOnError: true,
        );

        expect(imgFile.existsSync(), isTrue);
        expect(imgFile.readAsBytesSync(), imgBytes);
        expect(File(p.join(tempDocsDir.path, 'only_img.png')).existsSync(),
            isFalse);
      },
    );

    test(
      '12. Preserving only <docsDir>/only_root.png does NOT create <docsDir>/images/only_root.png on restore',
      () {
        final rollbackDir = Directory(p.join(tempTestDir.path, 'rb_12'))
          ..createSync(recursive: true);
        final rootBytes = utf8.encode('only-root-bucket-12');

        final rootFile = File(p.join(tempDocsDir.path, 'only_root.png'))
          ..writeAsBytesSync(rootBytes, flush: true);

        RestoreEngine.preserveCurrentAttachmentsForTest(
          docsDir: tempDocsDir,
          rollbackDir: rollbackDir,
        );
        rootFile.deleteSync();

        RestoreEngine.restorePreservedAttachmentsForTest(
          docsDir: tempDocsDir,
          rollbackDir: rollbackDir,
          throwOnError: true,
        );

        expect(rootFile.existsSync(), isTrue);
        expect(rootFile.readAsBytesSync(), rootBytes);
        expect(
          File(p.join(tempDocsDir.path, 'images', 'only_root.png'))
              .existsSync(),
          isFalse,
        );
      },
    );

    test(
      '13. Unsafe manifest path (../escape.png or images/sub/nested.png) throws StateError when throwOnError: true',
      () {
        final rollbackDir1 = Directory(p.join(tempTestDir.path, 'rb_13_a'))
          ..createSync(recursive: true);
        File(p.join(rollbackDir1.path, 'attachments_manifest.json'))
            .writeAsStringSync(jsonEncode({'../escape.png': 'abc'}));

        expect(
          () => RestoreEngine.restorePreservedAttachmentsForTest(
            docsDir: tempDocsDir,
            rollbackDir: rollbackDir1,
            throwOnError: true,
          ),
          throwsStateError,
        );

        final rollbackDir2 = Directory(p.join(tempTestDir.path, 'rb_13_b'))
          ..createSync(recursive: true);
        File(p.join(rollbackDir2.path, 'attachments_manifest.json'))
            .writeAsStringSync(jsonEncode({'images/sub/nested.png': 'abc'}));

        expect(
          () => RestoreEngine.restorePreservedAttachmentsForTest(
            docsDir: tempDocsDir,
            rollbackDir: rollbackDir2,
            throwOnError: true,
          ),
          throwsStateError,
        );
      },
    );

    test(
      '14. Missing preserved attachment file in rollbackDir throws when throwOnError: true',
      () {
        final rollbackDir = Directory(p.join(tempTestDir.path, 'rb_14'))
          ..createSync(recursive: true);
        File(p.join(rollbackDir.path, 'attachments_manifest.json'))
            .writeAsStringSync(jsonEncode({'images/missing.png': 'deadbeef'}));

        expect(
          () => RestoreEngine.restorePreservedAttachmentsForTest(
            docsDir: tempDocsDir,
            rollbackDir: rollbackDir,
            throwOnError: true,
          ),
          throwsA(isA<FileSystemException>()),
        );
      },
    );

    test(
      '15. Corrupted preserved attachment bytes (SHA-256 mismatch against attachments_manifest.json) throws StateError when throwOnError: true',
      () {
        final rollbackDir = Directory(p.join(tempTestDir.path, 'rb_15'))
          ..createSync(recursive: true);
        File(p.join(tempDocsDir.path, 'images', 'corrupt.png'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(utf8.encode('valid-bytes'), flush: true);

        RestoreEngine.preserveCurrentAttachmentsForTest(
          docsDir: tempDocsDir,
          rollbackDir: rollbackDir,
        );

        // Tamper with the preserved copy in rollbackDir.
        File(p.join(rollbackDir.path, 'attachments', 'images', 'corrupt.png'))
            .writeAsBytesSync(utf8.encode('tampered-bytes'), flush: true);

        expect(
          () => RestoreEngine.restorePreservedAttachmentsForTest(
            docsDir: tempDocsDir,
            rollbackDir: rollbackDir,
            throwOnError: true,
          ),
          throwsStateError,
        );
      },
    );

    test(
      '16. Existing .db files in docsDir are excluded from attachment rollback preservation',
      () {
        final rollbackDir = Directory(p.join(tempTestDir.path, 'rb_16'))
          ..createSync(recursive: true);
        File(p.join(tempDocsDir.path, 'quick_notes.db'))
            .writeAsBytesSync(utf8.encode('sqlite-db-bytes'), flush: true);
        File(p.join(tempDocsDir.path, 'photo.png'))
            .writeAsBytesSync(utf8.encode('photo-bytes'), flush: true);

        RestoreEngine.preserveCurrentAttachmentsForTest(
          docsDir: tempDocsDir,
          rollbackDir: rollbackDir,
        );

        expect(
          File(p.join(
                  rollbackDir.path, 'attachments', 'root', 'quick_notes.db'))
              .existsSync(),
          isFalse,
        );
        expect(
          File(p.join(rollbackDir.path, 'attachments', 'root', 'photo.png'))
              .existsSync(),
          isTrue,
        );

        final manifestFile =
            File(p.join(rollbackDir.path, 'attachments_manifest.json'));
        final manifest =
            jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
        expect(manifest.containsKey('root/quick_notes.db'), isFalse);
        expect(manifest.containsKey('root/photo.png'), isTrue);
      },
    );

    test(
      '17. Full RestoreEngine.restoreFromBackup() rollback restores both <docsDir>/dup.png and <docsDir>/images/dup.png with exact original distinct bytes when Stage 4 fails',
      () async {
        // Create a backup containing dup.png with new bytes.
        final backupDupPath = p.join(tempDocsDir.path, 'dup.png');
        final newBackupBytes = utf8.encode('backup-new-dup-bytes-17');
        File(backupDupPath).writeAsBytesSync(newBackupBytes, flush: true);

        final backupPath = await createBackupForUser(
          googleUser1,
          googleId: googleSub1,
          notes: [
            buildNote(
              id: 'note_with_dup_17',
              userId: googleUser1,
              title: 'Note With Dup',
              attachments: [
                {'path': backupDupPath},
              ],
            ),
          ],
        );

        // Set up pre-restore docsDir with distinct original bytes in root & images/.
        final origRootBytes = utf8.encode('original-root-dup-bytes-17');
        final origImagesBytes = utf8.encode('original-images-dup-bytes-17');
        final rootDupFile = File(p.join(tempDocsDir.path, 'dup.png'))
          ..writeAsBytesSync(origRootBytes, flush: true);
        final imagesDupFile =
            File(p.join(tempDocsDir.path, 'images', 'dup.png'))
              ..parent.createSync(recursive: true)
              ..writeAsBytesSync(origImagesBytes, flush: true);

        await initGoogleSession(userId: googleUser1, googleId: googleSub1);

        final result = await createRestoreEngine(
          forcePostCommitVerificationFailure: () => true,
        ).restoreFromBackup(
          backupFilePath: backupPath,
          customDocumentsDir: tempDocsDir,
        );

        expect(result.success, isFalse);
        expect(result.rolledBack, isTrue, reason: result.error?.toString());
        expect(result.error?.type, RestoreErrorType.verificationFailed);

        expect(rootDupFile.readAsBytesSync(), origRootBytes);
        expect(imagesDupFile.readAsBytesSync(), origImagesBytes);
      },
    );
  });

  // ── Group 3: Integration (Tests 18-20) ────────────────────────────────────
  group('Group 3 — Integration', () {
    test(
      '18. End-to-end offline backup -> Google-signed-in RestoreEngine.restoreFromBackup(forceOfflineOverride: true) preserves SessionManager active user identity while restoring notes/tasks',
      () async {
        final offlineBackupPath = await createBackupForUser(
          offlineUser,
          notes: [
            buildNote(
              id: 'off_note_18',
              userId: offlineUser,
              title: 'Migrated Offline Note',
            ),
          ],
          tasks: [
            buildTask(
              id: 'off_task_18',
              notificationId: 1801,
              userId: offlineUser,
              title: 'Migrated Offline Task',
              reminderEnabled: false,
            ),
          ],
        );

        await initGoogleSession(userId: googleUser1, googleId: googleSub1);

        final result = await createRestoreEngine().restoreFromBackup(
          backupFilePath: offlineBackupPath,
          customDocumentsDir: tempDocsDir,
          forceOfflineOverride: true,
        );

        expect(result.success, isTrue, reason: result.error?.toString());
        expect(SessionManager().activeUserId, googleUser1);
        expect(SessionManager().activeSessionType, SessionType.google);

        final notes = await queryUserRows('notes', googleUser1);
        final tasks = await queryUserRows('tasks', googleUser1);
        expect(notes.map((r) => r['id']).toList(), ['off_note_18']);
        expect(tasks.map((r) => r['id']).toList(), ['off_task_18']);
      },
    );

    test(
      '19. BackupRestoreController.downloadAndRestoreCloudBackup() passes forceOfflineOverride: false by default and surfaces mapRestoreError message when offlineOverrideNeeded is returned',
      () async {
        final offlineBackupPath = await createBackupForUser(
          offlineUser,
          notes: [buildNote(id: 'off_note_19', userId: offlineUser)],
        );

        await initGoogleSession(userId: googleUser1, googleId: googleSub1);
        final controller = createBackupRestoreController(
          storageAdapter:
              _FakeDownloadBackupStorageAdapter(File(offlineBackupPath)),
        );

        final tempDownloadDir =
            Directory(p.join(tempTestDir.path, 'cloud_dl_19'))
              ..createSync(recursive: true);

        final result = await controller.downloadAndRestoreCloudBackup(
          remoteFileId: 'cloud_offline_19',
          tempDownloadDir: tempDownloadDir,
          customDocumentsDir: tempDocsDir,
        );

        expect(result, isNotNull);
        expect(result!.success, isFalse);
        expect(result.error?.type, RestoreErrorType.identityMismatch);
        expect(
          result.validationResult?.identityStatus,
          BackupIdentityStatus.offlineOverrideNeeded,
        );
        expect(
          controller.errorMessage,
          BackupRestoreController.mapRestoreError(result),
        );
        expect(
          controller.errorMessage,
          contains('offline account'),
        );
      },
    );

    test(
      '20. RemoteBackupMetadata.toJson() / fromJson() / copyWith() round-trips requiresOfflineOverride accurately (defaulting to false when absent)',
      () {
        final base = buildSampleMetadata(requiresOfflineOverride: false);
        final baseJson = base.toJson();
        expect(baseJson.containsKey('requiresOfflineOverride'), isFalse);

        final parsedBase = RemoteBackupMetadata.fromJson(baseJson);
        expect(parsedBase.requiresOfflineOverride, isFalse);

        final flagged = base.copyWith(requiresOfflineOverride: true);
        expect(flagged.requiresOfflineOverride, isTrue);

        final flaggedJson = flagged.toJson();
        expect(flaggedJson['requiresOfflineOverride'], isTrue);

        final roundTripped =
            RemoteBackupMetadata.fromJsonString(flagged.toJsonString());
        expect(roundTripped.requiresOfflineOverride, isTrue);
        expect(roundTripped, flagged);

        final reverted = flagged.copyWith(requiresOfflineOverride: false);
        expect(reverted.requiresOfflineOverride, isFalse);
      },
    );
  });
}
