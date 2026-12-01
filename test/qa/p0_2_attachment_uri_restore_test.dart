// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audioplayers_platform_interface/audioplayers_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/providers/notes_provider.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/services/backup/attachment_uri_resolver.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_format.dart';
import 'package:quick_notes/services/backup/backup_integrity.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_serializer.dart';
import 'package:quick_notes/services/backup/backup_validator.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/zip_encoder.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/views/screens/note_editor_screen.dart';
import 'package:quick_notes/views/widgets/attachment_image_provider.dart';
import 'package:quick_notes/views/widgets/fullscreen_image_viewer.dart';
import 'package:quick_notes/views/widgets/new_image_widget.dart';
import 'package:quick_notes/views/widgets/new_single_document_editor.dart';
import 'package:quick_notes/views/widgets/rich_text_controller.dart';

// Valid 1x1 transparent PNG
const _valid1x1PngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

class _TestAudioplayersPlatform extends AudioplayersPlatformInterface {
  final Map<String, StreamController<AudioEvent>> _eventControllers = {};

  @override
  Future<void> create(String playerId) async {
    _eventControllers[playerId] = StreamController<AudioEvent>.broadcast();
  }

  @override
  Future<void> dispose(String playerId) async {
    await _eventControllers[playerId]?.close();
    _eventControllers.remove(playerId);
  }

  @override
  Future<void> emitError(String playerId, String code, String message) async {}
  @override
  Future<void> emitLog(String playerId, String message) async {}
  @override
  Future<int?> getCurrentPosition(String playerId) async => 0;
  @override
  Future<int?> getDuration(String playerId) async => 0;
  @override
  Future<void> pause(String playerId) async {}
  @override
  Future<void> release(String playerId) async {}
  @override
  Future<void> resume(String playerId) async {}
  @override
  Future<void> seek(String playerId, Duration position) async {}
  @override
  Future<void> setAudioContext(
      String playerId, AudioContext audioContext) async {}
  @override
  Future<void> setBalance(String playerId, double balance) async {}
  @override
  Future<void> setPlaybackRate(String playerId, double playbackRate) async {}
  @override
  Future<void> setPlayerMode(String playerId, PlayerMode playerMode) async {}
  @override
  Future<void> setReleaseMode(String playerId, ReleaseMode releaseMode) async {}
  @override
  Future<void> setSourceBytes(String playerId, Uint8List bytes,
      {String? mimeType}) async {}
  @override
  Future<void> setSourceUrl(String playerId, String url,
      {bool? isLocal, String? mimeType}) async {}
  @override
  Future<void> setVolume(String playerId, double volume) async {}
  @override
  Future<void> stop(String playerId) async {}
  @override
  Stream<AudioEvent> getEventStream(String playerId) {
    return _eventControllers
        .putIfAbsent(playerId, () => StreamController<AudioEvent>.broadcast())
        .stream;
  }
}

class _TestGlobalAudioplayersPlatform
    extends GlobalAudioplayersPlatformInterface {
  final StreamController<GlobalAudioEvent> _globalEventController =
      StreamController<GlobalAudioEvent>.broadcast();

  @override
  Future<void> init() async {}
  @override
  Future<void> setGlobalAudioContext(AudioContext ctx) async {}
  @override
  Future<void> emitGlobalLog(String message) async {}
  @override
  Future<void> emitGlobalError(String code, String message) async {}
  @override
  Stream<GlobalAudioEvent> getGlobalEventStream() =>
      _globalEventController.stream;
}

void _expectImageProviderResolvesToBytes(
  ImageProvider provider,
  Uint8List expectedBytes,
) {
  final effectiveProvider =
      provider is ResizeImage ? provider.imageProvider : provider;
  expect(effectiveProvider, isA<FileImage>());
  final file = (effectiveProvider as FileImage).file;
  expect(file.existsSync(), isTrue, reason: 'Missing file: ${file.path}');
  expect(file.readAsBytesSync(), equals(expectedBytes));
}

Future<void> _pumpAndSettleAttachmentImages(
  WidgetTester tester,
  Widget widget,
) async {
  await tester.pumpWidget(widget);
  // Step 1: allow cold AttachmentUriResolver.ensureInitialized() warmup to complete
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pump();
  // Step 2: allow FileImage async IO decoding / errorBuilder settlement to complete
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pump();
}

class _InMemoryNotesRepository implements NotesRepository {
  final List<Note> items;
  _InMemoryNotesRepository([List<Note>? initial])
      : items = List<Note>.from(initial ?? const []);

  @override
  Future<List<Note>> getNotes() async => List<Note>.from(items);
  @override
  Future<List<Note>> getTrashNotes() async => const [];
  @override
  Future<Note?> getNoteById(String id) async =>
      items.cast<Note?>().firstWhere((n) => n?.id == id, orElse: () => null);
  @override
  Future<List<Map<String, dynamic>>> queryNotesSummaryPaged({
    String? folderId,
    String? category,
    bool? isFavorite,
    bool? isArchived,
    bool isDeleted = false,
    int limit = 20,
    int offset = 0,
  }) async =>
      const [];
  @override
  Future<List<Note>> queryHabits() async => const [];
  @override
  Future<List<Note>> searchNotes(String query) async => const [];
  @override
  Future<int> insertNote(Note note) async {
    items.removeWhere((n) => n.id == note.id);
    items.add(note);
    return 1;
  }

  @override
  Future<int> updateNote(Note note) async {
    items.removeWhere((n) => n.id == note.id);
    items.add(note);
    return 1;
  }

  @override
  Future<int> togglePin(String id) async => 1;
  @override
  Future<int> toggleFavorite(String id) async => 1;
  @override
  Future<int> toggleArchive(String id) async => 1;
  @override
  Future<int> trashNote(String id) async => 1;
  @override
  Future<int> restoreNote(String id) async => 1;
  @override
  Future<int> deleteNote(String id) async {
    items.removeWhere((n) => n.id == id);
    return 1;
  }

  @override
  Future<int> emptyTrash() async => 1;
}

class _InMemoryFoldersRepository implements FoldersRepository {
  @override
  Future<List<Folder>> getFolders() async => const [];
  @override
  Future<List<Folder>> getTrashFolders() async => const [];
  @override
  Future<int> insertFolder(Folder folder) async => 1;
  @override
  Future<int> updateFolder(Folder folder) async => 1;
  @override
  Future<int> trashFolder(String id) async => 1;
  @override
  Future<int> restoreFolder(String id) async => 1;
  @override
  Future<int> deleteFolder(String id) async => 1;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;

  late Directory isolatedRootDir;
  late Directory docsDir;
  late Directory backupDir;
  final secureStorageStore = <String, String>{};
  late Uint8List pngBytes;

  late DatabaseService dbService;
  late SessionManager sessionManager;
  late SqliteFoldersRepository foldersRepo;
  late SqliteNotesRepository notesRepo;
  late SqliteTasksRepository tasksRepo;
  late BackupEngine backupEngine;
  late RestoreEngine restoreEngine;

  setUpAll(() async {
    pngBytes = Uint8List.fromList(base64Decode(_valid1x1PngBase64));
    isolatedRootDir =
        Directory.systemTemp.createTempSync('quicknotes_p0_2_qa_');
    SharedPreferences.setMockInitialValues({});

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async => docsDir.path,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall call) async {
        final args = Map<String, dynamic>.from(call.arguments as Map? ?? {});
        if (call.method == 'write') {
          secureStorageStore[args['key'] as String] = args['value'] as String;
        } else if (call.method == 'read') {
          return secureStorageStore[args['key'] as String];
        } else if (call.method == 'delete') {
          secureStorageStore.remove(args['key'] as String);
        }
        return null;
      },
    );
    for (final ch in const [
      'class.yiss.home_widget',
      'home_widget',
      'es.antonborri.home_widget',
      'dexterous.com/flutter_local_notifications',
      'com.llfbandit.record/messages',
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        MethodChannel(ch),
        (MethodCall call) async => true,
      );
    }

    AudioplayersPlatformInterface.instance = _TestAudioplayersPlatform();
    GlobalAudioplayersPlatformInterface.instance =
        _TestGlobalAudioplayersPlatform();

    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  tearDownAll(() {
    AttachmentUriResolver.resetCacheForTest();
    if (isolatedRootDir.existsSync()) {
      try {
        isolatedRootDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  setUp(() async {
    AttachmentUriResolver.resetCacheForTest();
    docsDir = Directory(
      p.join(isolatedRootDir.path,
          'docs_${DateTime.now().microsecondsSinceEpoch}'),
    )..createSync(recursive: true);
    backupDir = Directory(
      p.join(
          isolatedRootDir.path, 'bkp_${DateTime.now().microsecondsSinceEpoch}'),
    )..createSync(recursive: true);

    secureStorageStore.clear();
    SharedPreferences.setMockInitialValues({});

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
    await sessionManager.init();
    await sessionManager.saveSession(
      userId: 'usr_p0_2_google',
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
    restoreEngine = RestoreEngine(
      dbService: dbService,
      sessionManager: sessionManager,
      backupEngine: backupEngine,
    );
  });

  group('P0-2 (C1) — Canonical Attachment URI Resolution & Restore Suite', () {
    test(
        'Canonical resolver handles standard, spaces, Unicode, query, fragment, legacy forms, and traversal protection',
        () async {
      final imagesDir = Directory(p.join(docsDir.path, 'images'))
        ..createSync(recursive: true);
      final attachmentsSubDir = Directory(p.join(docsDir.path, 'attachments'))
        ..createSync(recursive: true);
      final legacyNestedDir = Directory(p.join(docsDir.path, 'legacy_sub'))
        ..createSync(recursive: true);

      final basicFile = File(p.join(imagesDir.path, 'basic.png'))
        ..writeAsBytesSync(pngBytes);
      final spacedFile =
          File(p.join(imagesDir.path, 'filename with spaces.png'))
            ..writeAsBytesSync(pngBytes);
      final unicodeFile = File(p.join(imagesDir.path, 'फोटो_नमस्ते_📸.png'))
        ..writeAsBytesSync(pngBytes);
      final rootLegacyFile = File(p.join(docsDir.path, 'root_legacy.png'))
        ..writeAsBytesSync(pngBytes);
      final attDirLegacyFile =
          File(p.join(attachmentsSubDir.path, 'att_legacy.png'))
            ..writeAsBytesSync(pngBytes);
      final nestedLegacyFile = File(p.join(legacyNestedDir.path, 'nested.png'))
        ..writeAsBytesSync(pngBytes);
      final literalHashFile = File(p.join(imagesDir.path, 'photo#1.png'))
        ..writeAsBytesSync(pngBytes);

      AttachmentUriResolver.setCustomDocumentsDir(docsDir.path);

      // 1. attachment://filename
      expect(
        AttachmentUriResolver.resolveLocalPathSync('attachment://basic.png'),
        equals(basicFile.path),
      );

      // 2. attachment://filename with spaces.png (raw & %20 encoded & file:// Uri.file encoded)
      expect(
        AttachmentUriResolver.resolveLocalPathSync(
            'attachment://filename with spaces.png'),
        equals(spacedFile.path),
      );
      expect(
        AttachmentUriResolver.resolveLocalPathSync(
            'attachment://filename%20with%20spaces.png'),
        equals(spacedFile.path),
      );
      expect(
        AttachmentUriResolver.resolveLocalPathSync(
            Uri.file(spacedFile.path).toString()),
        equals(spacedFile.path),
      );

      // 3. Unicode filename (raw & UTF-8 percent-encoded)
      expect(
        AttachmentUriResolver.resolveLocalPathSync(
            'attachment://फोटो_नमस्ते_📸.png'),
        equals(unicodeFile.path),
      );
      final encodedUnicode =
          'attachment://${Uri.encodeComponent('फोटो_नमस्ते_📸.png')}';
      expect(
        AttachmentUriResolver.resolveLocalPathSync(encodedUnicode),
        equals(unicodeFile.path),
      );

      // 4. URI with query component (?width=300&height=200)
      final parsedQuery = AttachmentUriResolver.parse(
        'attachment://filename with spaces.png?width=300&height=200&v=2',
      );
      expect(parsedQuery.cleanUri,
          equals('attachment://filename with spaces.png'));
      expect(parsedQuery.width, equals(300.0));
      expect(parsedQuery.height, equals(200.0));
      expect(parsedQuery.queryParameters['v'], equals('2'));
      expect(
        AttachmentUriResolver.resolveLocalPathSync(parsedQuery.rawUri),
        equals(spacedFile.path),
      );

      // 5. URI with fragment (#section) & combined query+fragment & literal '#' filename fallback
      final parsedFrag = AttachmentUriResolver.parse(
        'attachment://basic.png#hero-section',
      );
      expect(parsedFrag.cleanUri, equals('attachment://basic.png'));
      expect(parsedFrag.fragment, equals('hero-section'));
      expect(
        AttachmentUriResolver.resolveLocalPathSync(parsedFrag.rawUri),
        equals(basicFile.path),
      );

      final parsedCombined = AttachmentUriResolver.parse(
        'attachment://फोटो_नमस्ते_📸.png?width=280#preview',
      );
      expect(parsedCombined.width, equals(280.0));
      expect(parsedCombined.fragment, equals('preview'));
      expect(
        parsedCombined.cleanUri,
        equals('attachment://फोटो_नमस्ते_📸.png'),
      );
      expect(
        AttachmentUriResolver.resolveLocalPathSync(parsedCombined.rawUri),
        equals(unicodeFile.path),
      );

      // Literal '#' in filename resolves cleanly when on disk
      expect(
        AttachmentUriResolver.resolveLocalPathSync('attachment://photo#1.png'),
        equals(literalHashFile.path),
      );

      // 6. Legacy attachment URI forms already produced by existing backups
      expect(
        AttachmentUriResolver.resolveLocalPathSync('attachment:///basic.png'),
        equals(basicFile.path),
      );
      expect(
        AttachmentUriResolver.resolveLocalPathSync(
            'attachment://images/basic.png'),
        equals(basicFile.path),
      );
      expect(
        AttachmentUriResolver.resolveLocalPathSync(
            'attachment://./images/basic.png'),
        equals(basicFile.path),
      );
      expect(
        AttachmentUriResolver.resolveLocalPathSync(
            r'attachment://images\basic.png'),
        equals(basicFile.path),
      );
      expect(
        AttachmentUriResolver.resolveLocalPathSync(
            'attachment://root_legacy.png'),
        equals(rootLegacyFile.path),
      );
      expect(
        AttachmentUriResolver.resolveLocalPathSync(
            'attachment://attachments/att_legacy.png'),
        equals(attDirLegacyFile.path),
      );
      expect(
        AttachmentUriResolver.resolveLocalPathSync(
            'attachment://legacy_sub/nested.png'),
        equals(nestedLegacyFile.path),
      );
      expect(
        AttachmentUriResolver.resolveLocalPathSync(
            'images/basic.png?width=180'),
        equals(basicFile.path),
      );

      // Traversal attempt never leaves docsDir
      final traversalResolved = AttachmentUriResolver.resolveLocalPathSync(
        'attachment://../../secret.png',
      );
      expect(p.isWithin(docsDir.path, traversalResolved), isTrue);

      // Denormalization preserves spaces, Unicode, query, and fragment accurately
      final denormPosix = BackupSerializer.denormalizeAttachmentUri(
        'attachment://फोटो_नमस्ते_📸.png?width=300#sec',
        '/data/user/0/com.quicknotes.app/app_flutter/images',
      );
      expect(denormPosix, startsWith('file:///data/user/0/'));
      expect(denormPosix, endsWith('?width=300#sec'));

      // Missing attachment returns deterministic path without throwing
      final missingResolved = AttachmentUriResolver.resolveLocalPathSync(
        'attachment://does_not_exist.png?width=200#frag',
      );
      expect(missingResolved,
          equals(p.join(docsDir.path, 'images', 'does_not_exist.png')));
      expect(File(missingResolved).existsSync(), isFalse);

      // Remote & Flutter assets remain intact
      final parsedRemote = AttachmentUriResolver.parse(
        'https://example.com/photo.jpg?w=500&width=300#top',
      );
      expect(parsedRemote.isRemote, isTrue);
      expect(parsedRemote.width, equals(300.0));
      expect(
          parsedRemote.cleanUri, equals('https://example.com/photo.jpg?w=500'));
    });

    test(
        'Restored attachment -> file resolution & SQLite persistence across standard and legacy .qnb backups',
        () async {
      final imagesDir = Directory(p.join(docsDir.path, 'images'))
        ..createSync(recursive: true);
      final diagramFile = File(p.join(imagesDir.path, 'restored_diagram.png'))
        ..writeAsBytesSync(pngBytes);

      final folder = Folder(
        id: 'fld_p02',
        userId: 'usr_p0_2_google',
        name: 'Restored Folder',
        createdAt: DateTime.utc(2026, 3, 1),
      );
      await foldersRepo.insertFolder(folder);

      // Resized restored attachment referencing existing attachment://... with ?width=280#top
      final noteWithResized = Note(
        id: 'note_p02_roundtrip',
        userId: 'usr_p0_2_google',
        folderId: 'fld_p02',
        title: 'Roundtrip Restored Attachment',
        content:
            'Body\n![Diagram](${'file://${diagramFile.path}?width=280#top'})\n![Also](attachment://restored_diagram.png?width=280#sec)',
        tags: const ['qa'],
        attachments: [
          {'id': 'a1', 'path': 'file://${diagramFile.path}'}
        ],
        createdAt: DateTime.utc(2026, 3, 1),
        updatedAt: DateTime.utc(2026, 3, 1),
        colorValue: 0xFFFFFFFF,
      );
      await notesRepo.insertNote(noteWithResized);

      // Verify re-backup normalizes ?width=280#sec cleanly & passes BackupValidator
      final backupResult = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(backupResult.success, isTrue, reason: backupResult.error);

      // Simulate clean reinstall: wipe SQLite and attachment directories
      final db = await dbService.database;
      await db.delete('notes');
      await db.delete('folders');
      if (imagesDir.existsSync()) imagesDir.deleteSync(recursive: true);

      // Clear docs cache to simulate cold app restore
      AttachmentUriResolver.resetCacheForTest();
      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: backupResult.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue, reason: restoreRes.error?.message);

      // Query SQLite & resolve via canonical AttachmentUriResolver
      final restoredNotes = await notesRepo.getNotes();
      expect(restoredNotes.length, equals(1));
      final restoredNote = restoredNotes.first;
      expect(
          restoredNote.content, contains('attachment://restored_diagram.png'));

      final resolvedFilePath = await AttachmentUriResolver.resolveLocalPath(
        restoredNote.attachments.first['path'] as String,
        docsDirPath: docsDir.path,
      );
      expect(File(resolvedFilePath).existsSync(), isTrue);
      expect(File(resolvedFilePath).readAsBytesSync(), equals(pngBytes));

      // Also verify legacy existing .qnb archive forms (attachment:///..., attachment://images/...?width=220#frag,
      // and percent-encoded attachment://legacy%20spaced.png) restore & resolve cleanly!
      final legacyFolderJson = BackupSerializer.serializeFolders([folder]);
      final legacyNote = Note(
        id: 'note_legacy_archive',
        userId: 'usr_p0_2_google',
        folderId: 'fld_p02',
        title: 'Legacy Archive Note',
        content:
            '![L1](attachment://legacy_one.png)\n![L2](attachment://images/legacy_two.png)\n![L3](attachment://legacy%20spaced.png)',
        tags: const [],
        attachments: const [
          {'id': 'la1', 'path': 'attachment://legacy_one.png'},
          {'id': 'la2', 'path': 'attachment://images/legacy_two.png'},
          {'id': 'la3', 'path': 'attachment://legacy%20spaced.png'},
        ],
        createdAt: DateTime.utc(2026, 3, 2),
        updatedAt: DateTime.utc(2026, 3, 2),
        colorValue: 0xFFFFFFFF,
      );
      final legacyNotesJson = BackupSerializer.serializeNotes([legacyNote]);
      final legacyTasksJson = BackupSerializer.serializeTasks(const []);
      final foldersBytes = utf8.encode(legacyFolderJson);
      final notesBytes = utf8.encode(legacyNotesJson);
      final tasksBytes = utf8.encode(legacyTasksJson);

      final legacyChecksums = <String, String>{
        BackupFormat.foldersDataFileName:
            BackupIntegrity.sha256Bytes(foldersBytes),
        BackupFormat.notesDataFileName: BackupIntegrity.sha256Bytes(notesBytes),
        BackupFormat.tasksDataFileName: BackupIntegrity.sha256Bytes(tasksBytes),
        'attachments/legacy_one.png': BackupIntegrity.sha256Bytes(pngBytes),
        'attachments/images/legacy_two.png':
            BackupIntegrity.sha256Bytes(pngBytes),
        'attachments/legacy%20spaced.png':
            BackupIntegrity.sha256Bytes(pngBytes),
      };
      final legacyManifestDraft = BackupManifest(
        formatVersion: BackupFormat.formatVersion,
        backupId: 'bkp_legacy_p02',
        createdAt: DateTime.utc(2026, 3, 2),
        databaseSchemaVersion: BackupFormat.databaseSchemaVersion,
        appVersion: BackupFormat.defaultAppVersion,
        identity: BackupManifestIdentity(
          provider: 'google',
          providerUserIdHash: BackupIntegrity.sha256String('usr_p0_2_google'),
          email: '',
        ),
        contents: BackupContentCounts(
          folders: 1,
          notes: 1,
          tasks: 0,
          attachments: 3,
        ),
        checksums: legacyChecksums,
      );
      final legacyFinalChecksums = Map<String, String>.from(legacyChecksums)
        ..['manifest'] = legacyManifestDraft.computeManifestChecksum();
      final legacyManifest = BackupManifest(
        formatVersion: legacyManifestDraft.formatVersion,
        backupId: legacyManifestDraft.backupId,
        createdAt: legacyManifestDraft.createdAt,
        databaseSchemaVersion: legacyManifestDraft.databaseSchemaVersion,
        appVersion: legacyManifestDraft.appVersion,
        identity: legacyManifestDraft.identity,
        contents: legacyManifestDraft.contents,
        checksums: legacyFinalChecksums,
      );
      final legacyEntries = <ZipInputEntry>[
        ZipInputEntry(
          name: BackupFormat.manifestFileName,
          bytes: utf8.encode(legacyManifest.toJsonString()),
        ),
        ZipInputEntry(
            name: BackupFormat.foldersDataFileName, bytes: foldersBytes),
        ZipInputEntry(name: BackupFormat.notesDataFileName, bytes: notesBytes),
        ZipInputEntry(name: BackupFormat.tasksDataFileName, bytes: tasksBytes),
        ZipInputEntry(name: 'attachments/legacy_one.png', bytes: pngBytes),
        ZipInputEntry(
            name: 'attachments/images/legacy_two.png', bytes: pngBytes),
        ZipInputEntry(name: 'attachments/legacy%20spaced.png', bytes: pngBytes),
      ];
      final legacyQnbPath = p.join(backupDir.path, 'legacy_compat.qnb');
      File(legacyQnbPath).writeAsBytesSync(ZipEncoder.encode(legacyEntries));

      final validationResult = await BackupValidator.validate(
        archiveInput: BackupArchiveInput.fromZipBytes(
          File(legacyQnbPath).readAsBytesSync(),
        ),
      );
      expect(
        validationResult.isValid,
        isTrue,
        reason: validationResult.errors.map((e) => e.message).join('; '),
      );

      final legacyRestoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: legacyQnbPath,
        customDocumentsDir: docsDir,
      );
      expect(legacyRestoreRes.success, isTrue,
          reason: legacyRestoreRes.error?.message);

      final afterLegacyNotes = await notesRepo.getNotes();
      final lNote =
          afterLegacyNotes.firstWhere((n) => n.id == 'note_legacy_archive');
      for (final rawAtt in lNote.attachments) {
        final resolved = await AttachmentUriResolver.resolveLocalPath(
          '${rawAtt['path'] as String}?width=220#frag',
          docsDirPath: docsDir.path,
        );
        expect(File(resolved).existsSync(), isTrue);
        expect(File(resolved).readAsBytesSync(), equals(pngBytes));
      }
      // Verify unencoded spaces & triple-slash/dot-slash variants of legacy restored assets also resolve
      expect(
        File(await AttachmentUriResolver.resolveLocalPath(
          'attachment:///legacy_one.png?width=180#top',
          docsDirPath: docsDir.path,
        ))
            .readAsBytesSync(),
        equals(pngBytes),
      );
      expect(
        File(await AttachmentUriResolver.resolveLocalPath(
          'attachment://./images/legacy_two.png#sec',
          docsDirPath: docsDir.path,
        ))
            .readAsBytesSync(),
        equals(pngBytes),
      );
      expect(
        File(await AttachmentUriResolver.resolveLocalPath(
          'attachment://legacy spaced.png',
          docsDirPath: docsDir.path,
        ))
            .readAsBytesSync(),
        equals(pngBytes),
      );
    });

    testWidgets(
      'Restored attachment -> SingleDocumentEditor & NoteEditorScreen render standard, spaces, Unicode, query, and fragment URIs cleanly',
      (WidgetTester tester) async {
        final imagesDir = Directory(p.join(docsDir.path, 'images'))
          ..createSync(recursive: true);
        File(p.join(imagesDir.path, 'restored_std.png'))
            .writeAsBytesSync(pngBytes);
        File(p.join(imagesDir.path, 'filename with spaces.png'))
            .writeAsBytesSync(pngBytes);
        File(p.join(imagesDir.path, 'फोटो_नमस्ते_📸.png'))
            .writeAsBytesSync(pngBytes);

        // Ensure RichTextEditingController parser preserves spaces, Unicode, width, height, and strips query/fragment
        final controller = RichTextEditingController();
        const noteMarkdown = 'Intro line\n'
            '![Std](attachment://restored_std.png)\n'
            '![Spaced Cap](attachment://filename with spaces.png?width=260&height=160#hero)\n'
            '![Uni Cap](attachment://फोटो_नमस्ते_📸.png?width=240#sec)\n'
            'Outro line';
        controller.setMarkdown(noteMarkdown);
        final imgChars = controller.styledChars
            .where((c) => c.style.imageUrl != null)
            .toList();
        expect(imgChars.length, equals(3));
        expect(imgChars[0].style.imageUrl,
            equals('attachment://restored_std.png'));
        expect(imgChars[1].style.imageUrl,
            equals('attachment://filename with spaces.png'));
        expect(imgChars[1].style.imageWidth, equals(260.0));
        expect(imgChars[1].style.imageHeight, equals(160.0));
        expect(imgChars[1].style.imageCaption, equals('Spaced Cap'));
        expect(imgChars[2].style.imageUrl,
            equals('attachment://फोटो_नमस्ते_📸.png'));
        expect(imgChars[2].style.imageWidth, equals(240.0));

        final restoredNote = Note(
          id: 'note_editor_single_doc',
          userId: 'usr_p0_2_google',
          title: 'Restored Images Note',
          content: noteMarkdown,
          tags: const [],
          attachments: const [],
          createdAt: DateTime.utc(2026, 3, 1),
          updatedAt: DateTime.utc(2026, 3, 1),
          colorValue: 0xFFFFFFFF,
        );
        final persistedNote = (await tester.runAsync(() async {
          await notesRepo.insertNote(restoredNote);
          return notesRepo.getNotes();
        }))!
            .first;

        final notesProvider = NotesProvider(
          notesRepository: _InMemoryNotesRepository([persistedNote]),
          foldersRepository: _InMemoryFoldersRepository(),
        );

        // Cold cache test: reset docs dir cache so widgets trigger real async warmup via path_provider
        await tester.binding.setSurfaceSize(const Size(800, 2400));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        AttachmentUriResolver.resetCacheForTest();
        NoteEditorScreen.useSingleDocumentEditor = true;

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<NotesProvider>.value(value: notesProvider),
            ],
            child: MaterialApp(
              home: NoteEditorScreen(note: persistedNote),
            ),
          ),
        );
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 150)));
        await tester.pump();
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump();

        expect(tester.takeException(), isNull);
        expect(find.byType(NewSingleDocumentEditor), findsOneWidget);
        final newImageWidgets = tester
            .widgetList<NewImageWidget>(find.byType(NewImageWidget))
            .toList();
        expect(newImageWidgets.length, equals(3));
        expect(newImageWidgets[1].width, equals(260.0));
        expect(newImageWidgets[2].width, equals(240.0));

        // Verify all 3 decoded Image widgets load real PNG bytes without broken image placeholder
        expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
        expect(find.text('Error loading image'), findsNothing);
        final renderedImages =
            tester.widgetList<Image>(find.byType(Image)).toList();
        expect(renderedImages.length, greaterThanOrEqualTo(3));
        for (final img in renderedImages.where((i) => i.image is FileImage)) {
          _expectImageProviderResolvesToBytes(img.image, pngBytes);
        }

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 50));
      },
    );

    testWidgets(
      'Restored attachment -> Legacy Block Editor, Markdown Preview, FullscreenImageViewer, and FullScreenImageViewer',
      (WidgetTester tester) async {
        final imagesDir = Directory(p.join(docsDir.path, 'images'))
          ..createSync(recursive: true);
        File(p.join(imagesDir.path, 'filename with spaces.png'))
            .writeAsBytesSync(pngBytes);
        File(p.join(imagesDir.path, 'फोटो_नमस्ते_📸.png'))
            .writeAsBytesSync(pngBytes);

        // 1. Legacy Block Editor (NoteEditorScreen.useSingleDocumentEditor = false) + ResizableImageWidget
        final legacyNote = Note(
          id: 'note_editor_legacy_blocks',
          userId: 'usr_p0_2_google',
          title: 'Legacy Blocks Note',
          content:
              '![Spaced](attachment://filename with spaces.png?width=250#sec)\n'
              'Middle paragraph\n'
              '![Unicode](attachment://फोटो_नमस्ते_📸.png#frag)',
          tags: const [],
          attachments: const [],
          createdAt: DateTime.utc(2026, 3, 1),
          updatedAt: DateTime.utc(2026, 3, 1),
          colorValue: 0xFFFFFFFF,
        );
        final notesProvider = NotesProvider(
          notesRepository: _InMemoryNotesRepository([legacyNote]),
          foldersRepository: _InMemoryFoldersRepository(),
        );

        await tester.binding.setSurfaceSize(const Size(800, 1800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        AttachmentUriResolver.resetCacheForTest();
        NoteEditorScreen.useSingleDocumentEditor = false;
        addTearDown(() => NoteEditorScreen.useSingleDocumentEditor = true);

        await _pumpAndSettleAttachmentImages(
          tester,
          MultiProvider(
            providers: [
              ChangeNotifierProvider<NotesProvider>.value(value: notesProvider),
            ],
            child: MaterialApp(
              home: NoteEditorScreen(note: legacyNote),
            ),
          ),
        );

        expect(tester.takeException(), isNull);
        final resizableWidgets = tester
            .widgetList<ResizableImageWidget>(find.byType(ResizableImageWidget))
            .toList();
        expect(resizableWidgets.length, equals(2));
        expect(resizableWidgets.first.initialWidth, equals(250.0));
        expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
        expect(find.text('Error loading image'), findsNothing);
        for (final img in tester.widgetList<Image>(find.byType(Image))) {
          _expectImageProviderResolvesToBytes(img.image, pngBytes);
        }

        // Tap first ResizableImageWidget (wait past double-tap arena timeout) -> tap Fullscreen toolbar action -> opens FullscreenImageViewer
        await tester.tap(find.byType(ResizableImageWidget).first);
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text('Fullscreen'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 120)));
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(FullscreenImageViewer), findsOneWidget);
        expect(find.byIcon(Icons.broken_image_outlined), findsNothing);

        // 2. Markdown Preview preparation & rendering (spaces + Unicode + query + fragment) -> FullScreenImageViewer
        const previewMarkdown =
            '![Spaced](attachment://filename with spaces.png?width=250#sec)\n\n'
            '![Unicode](attachment://फोटो_नमस्ते_📸.png?width=240#frag)';
        final preparedMd =
            AttachmentUriResolver.prepareMarkdownForCommonMarkPreview(
          previewMarkdown,
        );
        AttachmentUriResolver.resetCacheForTest();
        await _pumpAndSettleAttachmentImages(
          tester,
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: MarkdownBody(
                  data: preparedMd,
                  sizedImageBuilder: (config) {
                    final rawUri = config.uri.toString();
                    return GestureDetector(
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) =>
                              FullScreenImageViewer(imagePath: rawUri),
                        ),
                      ),
                      child: SizedBox(
                        width: config.width ?? 100,
                        height: config.height ?? 100,
                        child: AttachmentUriImageBuilder(
                          imagePath: rawUri,
                          builder: (_, provider) => Image(
                            image: provider,
                            width: config.width ?? 100,
                            height: config.height ?? 100,
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull);
        expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
        final previewImages =
            tester.widgetList<Image>(find.byType(Image)).toList();
        expect(previewImages.length, equals(2));
        for (final img in previewImages) {
          _expectImageProviderResolvesToBytes(img.image, pngBytes);
        }

        // Tap preview image -> navigates to FullScreenImageViewer with cold resolution support
        AttachmentUriResolver.resetCacheForTest();
        await tester.tap(find.byType(Image).first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 120)));
        await tester.pump();
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 120)));
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(FullScreenImageViewer), findsOneWidget);
        expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
        final mdFullImg = tester.widget<Image>(
          find.descendant(
            of: find.byType(FullScreenImageViewer),
            matching: find.byType(Image),
          ),
        );
        _expectImageProviderResolvesToBytes(mdFullImg.image, pngBytes);

        // 3. Standalone cold pump of FullscreenImageViewer & FullScreenImageViewer across spaced + Unicode + query + fragment
        for (final uri in const [
          'attachment://filename with spaces.png?width=250#sec',
          'attachment://फोटो_नमस्ते_📸.png?width=240#frag',
        ]) {
          await tester.pumpWidget(const SizedBox());
          AttachmentUriResolver.resetCacheForTest();
          await _pumpAndSettleAttachmentImages(
            tester,
            MaterialApp(
              key: UniqueKey(),
              home: FullscreenImageViewer(
                imagePath: uri,
                heroTag: 'hero_${uri.hashCode}',
              ),
            ),
          );
          expect(tester.takeException(), isNull);
          expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
          expect(find.text('Error loading image'), findsNothing);
          final fsImg = tester.widget<Image>(
            find.descendant(
              of: find.byType(FullscreenImageViewer),
              matching: find.byType(Image),
            ),
          );
          _expectImageProviderResolvesToBytes(fsImg.image, pngBytes);

          await tester.pumpWidget(const SizedBox());
          AttachmentUriResolver.resetCacheForTest();
          await _pumpAndSettleAttachmentImages(
            tester,
            MaterialApp(
              key: UniqueKey(),
              home: FullScreenImageViewer(imagePath: uri),
            ),
          );
          expect(tester.takeException(), isNull);
          expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
          final mdViewerImg = tester.widget<Image>(
            find.descendant(
              of: find.byType(FullScreenImageViewer),
              matching: find.byType(Image),
            ),
          );
          _expectImageProviderResolvesToBytes(mdViewerImg.image, pngBytes);
        }

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 50));
      },
    );

    testWidgets(
      'Missing attachment renders deterministic placeholder across editor and fullscreen viewers without crashing',
      (WidgetTester tester) async {
        const missingUris = [
          'attachment://missing_basic.png',
          'attachment://missing with spaces.png?width=250#sec',
          'attachment://अनुपस्थित_📸.png#frag',
        ];

        for (final uri in missingUris) {
          // 1. NewImageWidget
          await _pumpAndSettleAttachmentImages(
            tester,
            MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: NewImageWidget(
                    imagePath: uri,
                    onTap: () {},
                    onResize: (_) {},
                    onDelete: () {},
                  ),
                ),
              ),
            ),
          );
          expect(tester.takeException(), isNull);
          expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
          expect(find.text('Error loading image'), findsOneWidget);

          // 2. ResizableImageWidget
          await _pumpAndSettleAttachmentImages(
            tester,
            MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: ResizableImageWidget(
                    index: 0,
                    imagePath: uri,
                    initialWidth: null,
                    caption: null,
                    onUpdate: (_, __) {},
                    onDelete: () {},
                  ),
                ),
              ),
            ),
          );
          expect(tester.takeException(), isNull);
          expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
          expect(find.text('Error loading image'), findsOneWidget);

          // 3. FullscreenImageViewer
          await _pumpAndSettleAttachmentImages(
            tester,
            MaterialApp(
              home: FullscreenImageViewer(
                imagePath: uri,
                heroTag: 'missing_${uri.hashCode}',
              ),
            ),
          );
          expect(tester.takeException(), isNull);
          expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
          expect(find.text('Error loading image'), findsOneWidget);

          // 4. FullScreenImageViewer (Markdown preview viewer)
          await _pumpAndSettleAttachmentImages(
            tester,
            MaterialApp(
              home: FullScreenImageViewer(imagePath: uri),
            ),
          );
          expect(tester.takeException(), isNull);
          expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
        }

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 50));
      },
    );
  });
}
