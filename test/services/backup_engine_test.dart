import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_format.dart';
import 'package:quick_notes/services/backup/backup_validator.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DatabaseService dbService;
  late SessionManager sessionManager;
  late SqliteFoldersRepository foldersRepo;
  late SqliteNotesRepository notesRepo;
  late SqliteTasksRepository tasksRepo;
  late BackupEngine backupEngine;

  late Directory tempTestDir;
  late Directory tempBackupDir;
  late Directory tempDocsDir;

  const testUserIdA = 'usr_backup_test_user_a';
  const testUserIdB = 'usr_backup_test_user_b';

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async => '.',
    );

    final secureStorageStore = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall methodCall) async {
        if (methodCall.method == 'write') {
          final args = Map<String, dynamic>.from(methodCall.arguments as Map);
          secureStorageStore[args['key'] as String] = args['value'] as String;
          return null;
        } else if (methodCall.method == 'read') {
          final args = Map<String, dynamic>.from(methodCall.arguments as Map);
          return secureStorageStore[args['key'] as String];
        } else if (methodCall.method == 'delete') {
          final args = Map<String, dynamic>.from(methodCall.arguments as Map);
          secureStorageStore.remove(args['key'] as String);
          return null;
        }
        return null;
      },
    );

    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    dbService = DatabaseService.instance;
    await dbService.queryAll();

    final db = await dbService.database;
    await db.delete('notes');
    await db.delete('folders');
    await db.delete('tasks');
    await db.delete('sync_outbox');
    await db.delete('users');
    await db.delete('user_identities');
    await db.delete('user_profiles');

    sessionManager = SessionManager();
    await sessionManager.saveSession(
      userId: testUserIdA,
      sessionType: SessionType.google,
    );

    foldersRepo = SqliteFoldersRepository(dbService: dbService);
    notesRepo = SqliteNotesRepository(dbService: dbService);
    tasksRepo = SqliteTasksRepository(dbService: dbService);

    backupEngine = BackupEngine(
      foldersRepo: foldersRepo,
      notesRepo: notesRepo,
      tasksRepo: tasksRepo,
      sessionManager: sessionManager,
      dbService: dbService,
    );

    tempTestDir = Directory.systemTemp.createTempSync('qnb_test_');
    tempBackupDir = Directory(p.join(tempTestDir.path, 'backups'))..createSync(recursive: true);
    tempDocsDir = Directory(p.join(tempTestDir.path, 'docs'))..createSync(recursive: true);
  });

  tearDown(() {
    if (tempTestDir.existsSync()) {
      tempTestDir.deleteSync(recursive: true);
    }
  });

  group('Phase 1.9.3 — BackupEngine Tests', () {
    test('1. Successful backup creation generates valid .qnb file and passes validation', () async {
      final folder = Folder(id: 'f_work', userId: testUserIdA, name: 'Work', createdAt: DateTime.now());
      await foldersRepo.insertFolder(folder);

      // Create dummy image file in documents dir
      final imgFile = File(p.join(tempDocsDir.path, 'sample_chart.png'));
      imgFile.writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);

      final note = Note(
        id: 'n_doc1',
        userId: testUserIdA,
        title: 'Project Roadmap',
        content: 'Overview diagram: ![Chart](attachment://sample_chart.png)',
        tags: const ['roadmap', 'q3'],
        attachments: const [
          {'id': 'att_1', 'path': 'attachment://sample_chart.png'}
        ],
        folderId: 'f_work',
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        colorValue: 0xFF00FF00,
      );
      await notesRepo.insertNote(note);

      final task = TaskItem(
        id: 't_review',
        userId: testUserIdA,
        title: 'Review Roadmap',
        dueDate: DateTime.now(),
        priority: 'High',
        status: TaskStatus.waiting,
        folderId: 'f_work',
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      await tasksRepo.insertTask(task);

      final result = await backupEngine.createBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isTrue);
      expect(result.filePath, isNotNull);
      expect(File(result.filePath!).existsSync(), isTrue);

      expect(result.folderCount, equals(1));
      expect(result.noteCount, equals(1));
      expect(result.taskCount, equals(1));
      expect(result.attachmentCount, equals(1));

      // Post-creation validation passed
      expect(result.validationResult, isNotNull);
      expect(result.validationResult!.isValid, isTrue);
    });

    test('2. User data isolation: Backup includes ONLY active user data', () async {
      // Insert User A folder
      final folderA = Folder(id: 'f_user_a', userId: testUserIdA, name: 'User A Folder', createdAt: DateTime.now());
      await foldersRepo.insertFolder(folderA);

      // Switch session to User B and insert User B folder
      await sessionManager.saveSession(userId: testUserIdB, sessionType: SessionType.google);
      final folderB = Folder(id: 'f_user_b', userId: testUserIdB, name: 'User B Folder', createdAt: DateTime.now());
      await foldersRepo.insertFolder(folderB);

      // Switch back to User A
      await sessionManager.saveSession(userId: testUserIdA, sessionType: SessionType.google);

      final result = await backupEngine.createBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isTrue);
      expect(result.folderCount, equals(1)); // ONLY User A folder included
    });

    test('3. Missing local attachment asset fails backup and cleans up temporary .tmp file', () async {
      final noteWithMissingAttachment = Note(
        id: 'n_missing',
        userId: testUserIdA,
        title: 'Broken Attachment Note',
        content: 'Missing image: ![Missing](attachment://non_existent_file.png)',
        tags: const [],
        attachments: const [
          {'id': 'att_missing', 'path': 'attachment://non_existent_file.png'}
        ],
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        colorValue: 0xFFFFFFFF,
      );
      await notesRepo.insertNote(noteWithMissingAttachment);

      final result = await backupEngine.createBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isFalse);
      expect(result.error, contains('missing local attachment asset'));

      // Verify ZERO leftover .tmp files in backup directory
      final tmpFiles = tempBackupDir.listSync().where((f) => f.path.endsWith('.tmp'));
      expect(tmpFiles.isEmpty, isTrue);
    });

    test('4. Note with remote web image URL (e.g. picsum / 400) creates backup successfully without misidentifying as missing local attachment', () async {
      final noteWithWebImage = Note(
        id: 'n_web_img',
        userId: testUserIdA,
        title: 'Note with Web Image',
        content: 'Sample remote image: ![Remote Image](https://picsum.photos/200/400)',
        tags: const [],
        attachments: const [
          {'id': 'att_web', 'url': 'https://picsum.photos/200/400'}
        ],
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        colorValue: 0xFFFFFFFF,
      );
      await notesRepo.insertNote(noteWithWebImage);

      final result = await backupEngine.createBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isTrue);
      expect(result.attachmentCount, equals(0)); // Remote web image URL is not bundled as a local asset file
      expect(result.filePath, isNotNull);
      expect(File(result.filePath!).existsSync(), isTrue);
    });

    group('Phase 2 Step 3 — BackupEngine Hardening Tests', () {
      test('A. Atomic snapshot integration: captures active and trashed entities in one transaction', () async {
        // Active entities
        await foldersRepo.insertFolder(Folder(id: 'f_active', userId: testUserIdA, name: 'Active Folder', createdAt: DateTime.now()));
        await notesRepo.insertNote(Note(id: 'n_active', userId: testUserIdA, title: 'Active Note', content: 'Content', tags: const [], attachments: const [], createdAt: DateTime.now(), updatedAt: DateTime.now(), colorValue: 0xFFFFFFFF));
        await tasksRepo.insertTask(TaskItem(id: 't_active', userId: testUserIdA, title: 'Active Task', dueDate: DateTime.now(), priority: 'Medium', status: TaskStatus.waiting, createdAt: DateTime.now(), updatedAt: DateTime.now()));

        // Trash entities
        final trashFolder = Folder(id: 'f_trash', userId: testUserIdA, name: 'Trash Folder', isDeleted: true, deletedAt: DateTime.now(), createdAt: DateTime.now());
        final trashNote = Note(id: 'n_trash', userId: testUserIdA, title: 'Trash Note', content: 'Trash', isDeleted: true, deletedAt: DateTime.now(), tags: const [], attachments: const [], createdAt: DateTime.now(), updatedAt: DateTime.now(), colorValue: 0xFFFFFFFF);
        final trashTask = TaskItem(id: 't_trash', userId: testUserIdA, title: 'Trash Task', isDeleted: true, deletedAt: DateTime.now(), dueDate: DateTime.now(), priority: 'Low', status: TaskStatus.cancelled, createdAt: DateTime.now(), updatedAt: DateTime.now());

        final db = await dbService.database;
        await db.insert('folders', trashFolder.toMap());
        await db.insert('notes', trashNote.toMap());
        await db.insert('tasks', trashTask.toMap());

        final result = await backupEngine.createBackup(
          customBackupDir: tempBackupDir,
          customDocumentsDir: tempDocsDir,
        );

        expect(result.success, isTrue);
        expect(result.folderCount, equals(2));
        expect(result.noteCount, equals(2));
        expect(result.taskCount, equals(2));
        expect(result.validationResult!.isValid, isTrue);

        // Verify ZIP contents
        final zipBytes = File(result.filePath!).readAsBytesSync();
        final archiveInput = BackupArchiveInput.fromZipBytes(zipBytes);

        expect(archiveInput.hasFile(BackupFormat.foldersDataFileName), isTrue);
        expect(archiveInput.hasFile(BackupFormat.notesDataFileName), isTrue);
        expect(archiveInput.hasFile(BackupFormat.tasksDataFileName), isTrue);

        final rawFolders = jsonDecode(archiveInput.getFileString(BackupFormat.foldersDataFileName)!) as List;
        final rawNotes = jsonDecode(archiveInput.getFileString(BackupFormat.notesDataFileName)!) as List;
        final rawTasks = jsonDecode(archiveInput.getFileString(BackupFormat.tasksDataFileName)!) as List;

        expect(rawFolders.length, equals(2));
        expect(rawNotes.length, equals(2));
        expect(rawTasks.length, equals(2));
      });

      test('B. Manual missing attachment: strictly fails fast in BackupMode.manual', () async {
        final note = Note(
          id: 'n_manual_missing',
          userId: testUserIdA,
          title: 'Manual Missing',
          content: 'Missing: ![Missing](attachment://missing_asset.png)',
          tags: const [],
          attachments: const [
            {'id': 'att_1', 'path': 'attachment://missing_asset.png'}
          ],
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
          colorValue: 0xFFFFFFFF,
        );
        await notesRepo.insertNote(note);

        final result = await backupEngine.createBackup(
          customBackupDir: tempBackupDir,
          customDocumentsDir: tempDocsDir,
          mode: BackupMode.manual,
        );

        expect(result.success, isFalse);
        expect(result.error, contains('missing local attachment asset(s)'));
        expect(result.skippedAttachments, contains('missing_asset.png'));

        final tmpFiles = tempBackupDir.listSync().where((f) => f.path.endsWith('.tmp'));
        expect(tmpFiles.isEmpty, isTrue);
      });

      test('C. Automatic missing attachment: succeeds and reports warning in BackupMode.automatic', () async {
        final note = Note(
          id: 'n_auto_missing',
          userId: testUserIdA,
          title: 'Auto Missing',
          content: 'Missing: ![Photo](attachment://missing_photo.png)',
          tags: const [],
          attachments: const [
            {'id': 'att_auto', 'path': 'attachment://missing_photo.png'}
          ],
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
          colorValue: 0xFFFFFFFF,
        );
        await notesRepo.insertNote(note);

        final result = await backupEngine.createBackup(
          customBackupDir: tempBackupDir,
          customDocumentsDir: tempDocsDir,
          mode: BackupMode.automatic,
        );

        expect(result.success, isTrue);
        expect(result.hasSkippedAttachments, isTrue);
        expect(result.skippedAttachments, equals(['missing_photo.png']));
        expect(result.attachmentCount, equals(0));
        expect(result.validationResult!.isValid, isTrue);

        // Option A verification: pre-existing attachment:// URI is preserved verbatim and no synthetic file:// is generated
        final zipBytes = File(result.filePath!).readAsBytesSync();
        final archiveInput = BackupArchiveInput.fromZipBytes(zipBytes);
        final notesContent =
            archiveInput.getFileString(BackupFormat.notesDataFileName)!;
        expect(notesContent.contains('attachment://missing_photo.png'), isTrue);
        expect(notesContent.contains('file://'), isFalse);
      });

      test('D. Option A validator compatibility: preserves original reference and emits NO dangling attachment://', () async {
        const localPath = 'file:///data/user/0/com.quicknotes/cache/external_photo.jpg';
        final note = Note(
          id: 'n_option_a',
          userId: testUserIdA,
          title: 'Option A Note',
          content: 'Check diagram: ![Diagram]($localPath)',
          tags: const [],
          attachments: const [
            {'id': 'att_diag', 'path': localPath}
          ],
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
          colorValue: 0xFFFFFFFF,
        );
        await notesRepo.insertNote(note);

        final result = await backupEngine.createBackup(
          customBackupDir: tempBackupDir,
          customDocumentsDir: tempDocsDir,
          mode: BackupMode.automatic,
        );

        expect(result.success, isTrue);
        expect(result.skippedAttachments, contains('external_photo.jpg'));

        // Inspect notes.json inside archive
        final zipBytes = File(result.filePath!).readAsBytesSync();
        final archiveInput = BackupArchiveInput.fromZipBytes(zipBytes);
        final notesContent =
            archiveInput.getFileString(BackupFormat.notesDataFileName)!;

        // Invariant: MUST NOT contain dangling attachment://external_photo.jpg
        expect(notesContent.contains('attachment://external_photo.jpg'), isFalse);
        // Option A: Original URI is preserved in note content
        expect(notesContent.contains(localPath), isTrue);

        // BackupValidator passes
        expect(result.validationResult!.isValid, isTrue);
        expect(result.validationResult!.errors.isEmpty, isTrue);
      });

      test('E. Successfully bundled attachments: bundles real files while skipping missing ones in automatic mode', () async {
        // Write actual chart file
        final realFile = File(p.join(tempDocsDir.path, 'valid_chart.png'));
        realFile.writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02, 0x03, 0x04]);

        final note = Note(
          id: 'n_mixed_atts',
          userId: testUserIdA,
          title: 'Mixed Note',
          content: 'Real: ![Chart](attachment://valid_chart.png) Missing: ![Gone](attachment://gone.png)',
          tags: const [],
          attachments: const [
            {'id': 'att_real', 'path': 'attachment://valid_chart.png'},
            {'id': 'att_gone', 'path': 'attachment://gone.png'},
          ],
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
          colorValue: 0xFFFFFFFF,
        );
        await notesRepo.insertNote(note);

        final result = await backupEngine.createBackup(
          customBackupDir: tempBackupDir,
          customDocumentsDir: tempDocsDir,
          mode: BackupMode.automatic,
        );

        expect(result.success, isTrue);
        expect(result.attachmentCount, equals(1));
        expect(result.skippedAttachments, equals(['gone.png']));

        // Verify ZIP contents
        final zipBytes = File(result.filePath!).readAsBytesSync();
        final archiveInput = BackupArchiveInput.fromZipBytes(zipBytes);
        expect(archiveInput.hasFile('attachments/valid_chart.png'), isTrue);
        expect(archiveInput.hasFile('attachments/gone.png'), isFalse);
        expect(result.validationResult!.isValid, isTrue);
      });

      test('F. Backup size preflight: rejects backup before ZIP encoding if limit exceeded', () async {
        final engineWithTinyLimit = BackupEngine(
          sessionManager: sessionManager,
          dbService: dbService,
          maxUncompressedSizeLimit: 50, // 50 bytes ceiling
        );

        final note = Note(
          id: 'n_large',
          userId: testUserIdA,
          title: 'Large Note Title Exceeding Limit',
          content: 'This note content is much larger than 50 bytes and must trigger the preflight abort.',
          tags: const [],
          attachments: const [],
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
          colorValue: 0xFFFFFFFF,
        );
        await notesRepo.insertNote(note);

        final result = await engineWithTinyLimit.createBackup(
          customBackupDir: tempBackupDir,
          customDocumentsDir: tempDocsDir,
        );

        expect(result.success, isFalse);
        expect(result.error, contains('exceeds maximum allowed limit'));
      });

      test('F2. Disk space preflight: rejects backup if available filesystem space is insufficient', () async {
        final engineWithNoDiskSpace = BackupEngine(
          sessionManager: sessionManager,
          dbService: dbService,
          diskSpaceChecker: (dir) async => 10, // only 10 bytes free
        );

        final note = Note(
          id: 'n_disk_test',
          userId: testUserIdA,
          title: 'Disk Test',
          content: 'Some note text',
          tags: const [],
          attachments: const [],
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
          colorValue: 0xFFFFFFFF,
        );
        await notesRepo.insertNote(note);

        final result = await engineWithNoDiskSpace.createBackup(
          customBackupDir: tempBackupDir,
          customDocumentsDir: tempDocsDir,
        );

        expect(result.success, isFalse);
        expect(result.error, contains('Insufficient disk space for backup'));
      });

      test('G. Default mode compatibility: omitting mode defaults to BackupMode.manual and fails fast', () async {
        final note = Note(
          id: 'n_default_compat',
          userId: testUserIdA,
          title: 'Default Compat Note',
          content: 'Missing: ![Missing](attachment://default_missing.png)',
          tags: const [],
          attachments: const [
            {'id': 'att_def', 'path': 'attachment://default_missing.png'}
          ],
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
          colorValue: 0xFFFFFFFF,
        );
        await notesRepo.insertNote(note);

        // Omit mode parameter completely
        final result = await backupEngine.createBackup(
          customBackupDir: tempBackupDir,
          customDocumentsDir: tempDocsDir,
        );

        expect(result.success, isFalse);
        expect(result.error, contains('missing local attachment asset(s)'));
      });

      test('H. Restore safety snapshot and full restore compatibility with automatic backup', () async {
        // 1. Create automatic backup with a note that had an unbundled missing attachment
        const missingPath = 'file:///cache/non_existent.png';
        final note = Note(
          id: 'n_restore_test',
          userId: testUserIdA,
          title: 'Note For Restore',
          content: 'Check this: ![Missing]($missingPath)',
          tags: const ['restorable'],
          attachments: const [
            {'id': 'att_1', 'path': missingPath}
          ],
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
          colorValue: 0xFF123456,
        );
        await notesRepo.insertNote(note);

        final autoBackupResult = await backupEngine.createBackup(
          customBackupDir: tempBackupDir,
          customDocumentsDir: tempDocsDir,
          mode: BackupMode.automatic,
        );

        expect(autoBackupResult.success, isTrue);

        // Clear note from database to simulate clean state before restore
        await notesRepo.deleteNote('n_restore_test');

        // 2. Restore from this archive using RestoreEngine
        final restoreEngine = RestoreEngine(
          dbService: dbService,
          sessionManager: sessionManager,
          backupEngine: backupEngine,
        );

        final restoreResult = await restoreEngine.restoreFromBackup(
          backupFilePath: autoBackupResult.filePath!,
          customDocumentsDir: tempDocsDir,
        );

        expect(restoreResult.success, isTrue);
        expect(restoreResult.noteCount, equals(1));

        // Verify restored note in database
        final dbNotes = await notesRepo.getNotes();
        expect(dbNotes.length, equals(1));
        expect(dbNotes.first.id, equals('n_restore_test'));
        expect(dbNotes.first.content, contains(missingPath));
      });
    });
  });
}
