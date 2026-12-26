import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/controllers/backup_restore_controller.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/services/backup/attachment_uri_resolver.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/backup_storage_adapter.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';

class _NoOpStorageAdapter implements BackupStorageAdapter {
  @override
  Future<void> deleteBackup(String remoteFileId) async {}

  @override
  Future<File> downloadBackup({
    required String remoteFileId,
    required File destinationLocalFile,
  }) async =>
      destinationLocalFile;

  @override
  Future<List<RemoteBackupMetadata>> listBackups() async => const [];

  @override
  Future<RemoteBackupMetadata> uploadBackup({
    required File localBackupFile,
    required BackupManifest manifest,
  }) {
    throw UnimplementedError();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const userA = 'user_attach_a';
  const userB = 'user_attach_b';

  late Directory tempTestDir;
  late Directory tempDocsDir;
  late Directory tempImagesDir;
  late DatabaseService dbService;
  late SessionManager sessionManager;
  late SqliteFoldersRepository foldersRepo;
  late SqliteNotesRepository notesRepo;
  late SqliteTasksRepository tasksRepo;
  late BackupRestoreController controller;

  Note buildNote({
    required String id,
    String userId = userA,
    String title = 'Test Note',
    String content = '',
    List<Map<String, dynamic>> attachments = const [],
    bool isDeleted = false,
    bool isLocked = false,
  }) {
    final now = DateTime.utc(2026, 7, 1);
    return Note(
      id: id,
      userId: userId,
      title: title,
      content: content,
      tags: const [],
      attachments: attachments,
      isDeleted: isDeleted,
      isLocked: isLocked,
      createdAt: now,
      updatedAt: now,
      colorValue: 0xFFFFFFFF,
    );
  }

  File createImageFile(String filename) {
    final file = File(p.join(tempImagesDir.path, filename));
    file.createSync(recursive: true);
    file.writeAsBytesSync(const [0x89, 0x50, 0x4E, 0x47]);
    return file;
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async => Directory.systemTemp.path,
    );

    final secureStorageStore = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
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
    tempTestDir = Directory.systemTemp.createTempSync('attach_count_test_');
    tempDocsDir = Directory(p.join(tempTestDir.path, 'docs'))
      ..createSync(recursive: true);
    tempImagesDir = Directory(p.join(tempDocsDir.path, 'images'))
      ..createSync(recursive: true);

    AttachmentUriResolver.resetCacheForTest();
    AttachmentUriResolver.setCustomDocumentsDir(tempDocsDir.path);

    dbService = DatabaseService.instance;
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
      userId: userA,
      sessionType: SessionType.google,
    );

    foldersRepo = SqliteFoldersRepository(dbService: dbService);
    notesRepo = SqliteNotesRepository(dbService: dbService);
    tasksRepo = SqliteTasksRepository(dbService: dbService);

    final backupEngine = BackupEngine(
      foldersRepo: foldersRepo,
      notesRepo: notesRepo,
      tasksRepo: tasksRepo,
      sessionManager: sessionManager,
      dbService: dbService,
    );

    final restoreEngine = RestoreEngine(
      dbService: dbService,
      sessionManager: sessionManager,
      backupEngine: backupEngine,
    );

    controller = BackupRestoreController(
      backupEngine: backupEngine,
      restoreEngine: restoreEngine,
      storageAdapter: _NoOpStorageAdapter(),
      sessionManager: sessionManager,
    );
  });

  tearDown(() async {
    AttachmentUriResolver.resetCacheForTest();
    await BackupOperationLock().release();
    if (tempTestDir.existsSync()) {
      tempTestDir.deleteSync(recursive: true);
    }
  });

  group('BackupRestoreController.fetchCurrentDataCounts() attachment counting',
      () {
    test('1. No attachments returns attachments: 0', () async {
      await notesRepo.insertNote(
        buildNote(id: 'n_empty', content: 'Plain text note with no images.'),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts, equals({'notes': 1, 'folders': 0, 'tasks': 0, 'attachments': 0}));
    });

    test('2. One attachment via Markdown image or note.attachments returns 1',
        () async {
      await notesRepo.insertNote(
        buildNote(
          id: 'n_md_one',
          content: '![cover](attachment://cover.png)',
        ),
      );
      expect(
        (await controller.fetchCurrentDataCounts())['attachments'],
        equals(1),
      );

      // Replace with attachment metadata only
      await notesRepo.deleteNote('n_md_one');
      await notesRepo.insertNote(
        buildNote(
          id: 'n_meta_one',
          attachments: [
            {'path': 'attachment://voice_memo.m4a', 'type': 'audio'},
          ],
        ),
      );
      expect(
        (await controller.fetchCurrentDataCounts())['attachments'],
        equals(1),
      );
    });

    test('3. Multiple unique attachments across multiple notes', () async {
      await notesRepo.insertNote(
        buildNote(
          id: 'n_multi_1',
          content: '![a](attachment://a.png)\n![b](attachment://b.jpg)',
        ),
      );
      await notesRepo.insertNote(
        buildNote(
          id: 'n_multi_2',
          content: '![c](attachment://c.webp)',
          attachments: [
            {'path': 'attachment://d.m4a', 'type': 'audio'},
          ],
        ),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts['notes'], equals(2));
      expect(counts['attachments'], equals(4));
    });

    test(
        '4. Repeated references to the same attachment (same/different notes, case-insensitive) count once',
        () async {
      await notesRepo.insertNote(
        buildNote(
          id: 'n_dup_1',
          content:
              '![first](attachment://Hero.PNG)\n![second](attachment://hero.png)',
        ),
      );
      await notesRepo.insertNote(
        buildNote(
          id: 'n_dup_2',
          content: '![third](attachment://HERO.png)',
          attachments: [
            {'path': 'attachment://hero.PNG'},
          ],
        ),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts['attachments'], equals(1));
    });

    test(
        '5. Same attachment referenced through BOTH Markdown and note.attachments (attachment:// and local docsDir path) counts once',
        () async {
      final localHeroFile = createImageFile('hero.png');

      await notesRepo.insertNote(
        buildNote(
          id: 'n_both_refs',
          content: '![hero](attachment://hero.png)',
          attachments: [
            {'path': localHeroFile.path, 'type': 'image'},
            {'path': 'attachment://hero.png', 'type': 'image'},
          ],
        ),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts['attachments'], equals(1));
    });

    test('6. Deleted notes (isDeleted = 1) are excluded from attachment count',
        () async {
      await notesRepo.insertNote(
        buildNote(
          id: 'n_active',
          content: '![keep](attachment://keep.png)',
        ),
      );
      await notesRepo.insertNote(
        buildNote(
          id: 'n_deleted',
          content: '![gone](attachment://gone.png)',
          attachments: [
            {'path': 'attachment://gone_meta.m4a'},
          ],
          isDeleted: true,
        ),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts['notes'], equals(1));
      expect(counts['attachments'], equals(1));
    });

    test('7. Notes with empty attachment lists ([]) return 0', () async {
      await notesRepo.insertNote(
        buildNote(
          id: 'n_empty_list',
          content: 'Just words',
          attachments: const [],
        ),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts['attachments'], equals(0));
    });

    test(
        '8. Multiple users with separate attachment references: active user sees only own non-deleted note attachments',
        () async {
      await notesRepo.insertNote(
        buildNote(
          id: 'n_user_a',
          content: '![a1](attachment://user_a_1.png)',
          attachments: [
            {'path': 'attachment://user_a_2.png'},
          ],
        ),
      );

      // SqliteNotesRepository.insertNote scopes userId to the active session.
      await sessionManager.saveSession(
        userId: userB,
        sessionType: SessionType.google,
      );
      await notesRepo.insertNote(
        buildNote(
          id: 'n_user_b',
          userId: userB,
          content: '![b1](attachment://user_b_1.png)',
          attachments: [
            {'path': 'attachment://user_b_2.png'},
          ],
        ),
      );

      // Switch back to userA and verify isolation
      await sessionManager.saveSession(
        userId: userA,
        sessionType: SessionType.google,
      );
      final countsA = await controller.fetchCurrentDataCounts();
      expect(countsA['notes'], equals(1));
      expect(countsA['attachments'], equals(2));

      // Switch active user to userB
      await sessionManager.saveSession(
        userId: userB,
        sessionType: SessionType.google,
      );
      final countsB = await controller.fetchCurrentDataCounts();
      expect(countsB['notes'], equals(1));
      expect(countsB['attachments'], equals(2));
    });

    test(
        '9. attachment:// URI normalization (query/fragment stripping, attachment://images/foo.png, URL-encoded spaces)',
        () async {
      createImageFile('my photo.png');

      // 1) Query/fragment stripping: attachment://foo.png?width=200#section == attachment://foo.png
      // 2) Subdirectory prefix with query vs plain: attachment://images/foo.png?v=1 strips to foo.png,
      //    while attachment://images/foo.png (no query/fragment) is preserved as images/foo.png
      // 3) URL-encoded spaces: attachment://my%20photo.png resolves to my photo.png on disk
      await notesRepo.insertNote(
        buildNote(
          id: 'n_norm_uri',
          content: [
            '![q](attachment://foo.png?width=200#section)',
            '![base](attachment://foo.png)',
            '![subQ](attachment://images/foo.png?v=1)',
            '![subPlain](attachment://images/foo.png)',
            '![enc](attachment://my%20photo.png)',
          ].join('\n'),
          attachments: [
            {'path': 'attachment://my photo.png'},
          ],
        ),
      );

      // Unique normalized keys: foo.png, images/foo.png, my photo.png => 3
      final counts = await controller.fetchCurrentDataCounts();
      expect(counts['attachments'], equals(3));
    });

    test(
        '10. Markdown image URI normalization (file:// and <docsDir>/images/pic.jpg normalized to attachment://pic.jpg)',
        () async {
      final picFile = createImageFile('pic.jpg');
      final fileUri = Uri.file(picFile.path).toString();

      await notesRepo.insertNote(
        buildNote(
          id: 'n_md_norm',
          content: [
            '![abs](${picFile.path})',
            '![fileUri]($fileUri)',
            '![att](attachment://pic.jpg)',
          ].join('\n'),
        ),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts['attachments'], equals(1));
    });

    test(
        '11. Missing local attachment files: note referencing attachment://missing.png without file on disk is counted deterministically as a referenced local attachment',
        () async {
      // Do NOT create missing.png on disk.
      // fetchCurrentDataCounts() counts unique normalized attachment:// references
      // referenced by active-user non-deleted notes, without requiring disk presence.
      await notesRepo.insertNote(
        buildNote(
          id: 'n_missing_disk',
          content: '![missing](attachment://missing.png)',
        ),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts['attachments'], equals(1));
    });

    test(
        '12. Unrelated files placed in docsDir / docsDir/images NOT referenced by any active-user note are NOT counted',
        () async {
      createImageFile('orphan_in_images.png');
      final orphanRoot = File(p.join(tempDocsDir.path, 'orphan_root.png'));
      orphanRoot.writeAsBytesSync(const [0x89, 0x50, 0x4E, 0x47]);

      await notesRepo.insertNote(
        buildNote(
          id: 'n_no_refs',
          content: 'No attachments referenced here.',
        ),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts['attachments'], equals(0));
    });

    test(
        '13. Malformed attachment references (null, empty string, invalid JSON in attachments column) handled safely without crashing or zeroing other notes',
        () async {
      await notesRepo.insertNote(
        buildNote(
          id: 'n_valid_other',
          content: '![ok](attachment://valid.png)',
        ),
      );

      final db = await dbService.database;
      final nowMs = DateTime.utc(2026, 7, 1).millisecondsSinceEpoch;

      // Insert raw rows with malformed/null/empty attachments column values
      await db.insert('notes', {
        'id': 'n_malformed_json',
        'userId': userA,
        'title': 'Malformed',
        'content': '',
        'tags': '[]',
        'attachments': '{not valid json[',
        'createdAt': nowMs,
        'updatedAt': nowMs,
        'colorValue': 0xFFFFFFFF,
        'isDeleted': 0,
        'isLocked': 0,
      });
      await db.insert('notes', {
        'id': 'n_null_att',
        'userId': userA,
        'title': 'Null Att',
        'content': '',
        'tags': '[]',
        'attachments': null,
        'createdAt': nowMs,
        'updatedAt': nowMs,
        'colorValue': 0xFFFFFFFF,
        'isDeleted': 0,
        'isLocked': 0,
      });
      await db.insert('notes', {
        'id': 'n_empty_str_att',
        'userId': userA,
        'title': 'Empty Str Att',
        'content': '',
        'tags': '[]',
        'attachments': '   ',
        'createdAt': nowMs,
        'updatedAt': nowMs,
        'colorValue': 0xFFFFFFFF,
        'isDeleted': 0,
        'isLocked': 0,
      });
      await notesRepo.insertNote(
        buildNote(
          id: 'n_malformed_entries',
          attachments: [
            {'path': null, 'url': ''},
            {'path': '   '},
            {'other': 'value'},
          ],
        ),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts['notes'], equals(5));
      expect(counts['attachments'], equals(1));
    });

    test(
        '14. Remote URLs, data URIs, and application asset references are NOT counted',
        () async {
      await notesRepo.insertNote(
        buildNote(
          id: 'n_non_local',
          content: [
            '![remote](https://example.com/a.png)',
            '![remoteHttp](http://example.com/b.png)',
            '![data](data:image/png;base64,iVBORw0KGgo=)',
            '![assetRel](assets/logo.png)',
            '![assetScheme](asset://icon.png)',
          ].join('\n'),
          attachments: [
            {'path': 'https://example.com/meta.png'},
            {'url': 'data:image/png;base64,AAAA'},
            {'path': 'assets/banner.png'},
            {'path': 'asset://badge.png'},
          ],
        ),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts['attachments'], equals(0));
    });

    test(
        '15. Vault-locked notes (isLocked = 1): encrypted content ciphertext is not scanned as Markdown, while non-empty note.attachments metadata is still counted',
        () async {
      await notesRepo.insertNote(
        buildNote(
          id: 'n_locked',
          isLocked: true,
          // Even if ciphertext or placeholder happens to contain Markdown-like syntax,
          // locked note content must NOT be scanned.
          content: '![should_not_scan](attachment://ciphertext_fake.png)',
          attachments: [
            {'path': 'attachment://locked_meta.png', 'type': 'image'},
          ],
        ),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts['notes'], equals(1));
      expect(counts['attachments'], equals(1));
    });
  });
}
