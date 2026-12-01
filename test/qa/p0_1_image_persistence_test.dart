import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:audioplayers_platform_interface/audioplayers_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:timezone/data/latest_all.dart' as tz;
import 'package:uuid/uuid.dart';

import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/providers/notes_provider.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/user_identity_repository.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/storage_service.dart';
import 'package:quick_notes/views/screens/note_editor_screen.dart';
import 'package:quick_notes/views/widgets/new_single_document_editor.dart';
import 'package:quick_notes/views/widgets/quick_notes_liquid_glass_back_button.dart';

class _TestAudioplayersPlatform extends AudioplayersPlatformInterface {
  final Map<String, StreamController<AudioEvent>> _eventControllers = {};

  @override
  Future<void> create(String playerId) async {}
  @override
  Future<void> dispose(String playerId) async {
    await _eventControllers[playerId]?.close();
    _eventControllers.remove(playerId);
  }

  @override
  Future<void> emitLog(String playerId, String message) async {}
  @override
  Future<void> emitError(String playerId, String code, String message) async {}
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
  Future<void> setAudioContext(String playerId, AudioContext ctx) async {}
  @override
  Future<void> setBalance(String playerId, double balance) async {}
  @override
  Future<void> setPlaybackRate(String playerId, double playbackRate) async {}
  @override
  Future<void> setPlayerMode(String playerId, PlayerMode playerMode) async {}
  @override
  Future<void> setReleaseMode(String playerId, ReleaseMode releaseMode) async {}
  @override
  Future<void> setSourceBytes(
    String playerId,
    Uint8List bytes, {
    String? mimeType,
  }) async {}
  @override
  Future<void> setSourceUrl(
    String playerId,
    String url, {
    bool? isLocal,
    String? mimeType,
  }) async {}
  @override
  Future<void> setVolume(String playerId, double volume) async {}
  @override
  Future<void> stop(String playerId) async {}
  @override
  Stream<AudioEvent> getEventStream(String playerId) => _eventControllers
      .putIfAbsent(playerId, () => StreamController<AudioEvent>.broadcast())
      .stream;
}

class _TestGlobalAudioplayersPlatform
    extends GlobalAudioplayersPlatformInterface {
  final StreamController<GlobalAudioEvent> _controller =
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
  Stream<GlobalAudioEvent> getGlobalEventStream() => _controller.stream;
}

class _FakeImagePicker extends ImagePicker {
  String? cameraPath;
  String? gallerySinglePath;
  List<String> galleryMultiPaths = const [];
  final List<ImageSource> pickImageCalls = [];
  int pickMultiImageCalls = 0;

  @override
  Future<XFile?> pickImage({
    required ImageSource source,
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool requestFullMetadata = true,
  }) async {
    pickImageCalls.add(source);
    final chosen =
        source == ImageSource.camera ? cameraPath : gallerySinglePath;
    if (chosen == null) return null;
    return XFile(chosen);
  }

  @override
  Future<List<XFile>> pickMultiImage({
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    bool requestFullMetadata = true,
    int? limit,
  }) async {
    pickMultiImageCalls++;
    return galleryMultiPaths.map(XFile.new).toList();
  }
}

class _NativeHttpOverrides extends HttpOverrides {}

class _LoopbackFontHttpClient implements HttpClient {
  final int targetPort;
  final HttpClient _inner = HttpOverrides.runWithHttpOverrides(
    () => HttpClient()..idleTimeout = Duration.zero,
    _NativeHttpOverrides(),
  );

  _LoopbackFontHttpClient(this.targetPort);

  Uri _rewrite(Uri url) => Uri(
        scheme: 'http',
        host: InternetAddress.loopbackIPv4.address,
        port: targetPort,
        path: url.path,
      );

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _inner.openUrl(method, _rewrite(url));

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);

  @override
  bool get autoUncompress => _inner.autoUncompress;

  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;

  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _valid1x1PngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const uuid = Uuid();
  late Directory rootDir;
  late Directory docsDir;
  late Directory cacheDir;
  late Directory backupDir;

  late DatabaseService dbService;
  late SessionManager sessionManager;
  late SqliteNotesRepository notesRepo;
  late SqliteFoldersRepository foldersRepo;
  late SqliteUserIdentityRepository identityRepo;
  late BackupEngine backupEngine;
  late RestoreEngine restoreEngine;
  late HttpServer fontServer;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    tz.initializeTimeZones();

    final fallbackFontBytes =
        File(p.join('google_fonts', 'Inter-Bold.ttf')).readAsBytesSync();
    fontServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fontServer.listen((req) async {
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.binary;
      req.response.add(fallbackFontBytes);
      await req.response.close();
    });

    rootDir = Directory.systemTemp.createTempSync('qn_p0_1_root_');
    docsDir = Directory(p.join(rootDir.path, 'docs'))..createSync(recursive: true);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async => docsDir.path,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall call) async => null,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('home_widget'),
      (MethodCall call) async => true,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('class.yiss.home_widget'),
      (MethodCall call) async => true,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('es.antonborri.home_widget'),
      (MethodCall call) async => true,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dexterous.com/flutter/local_notifications'),
      (MethodCall call) async => true,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/permissions/methods'),
      (MethodCall call) async => 1,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.record/messages'),
      (MethodCall call) async => null,
    );

    AudioplayersPlatformInterface.instance = _TestAudioplayersPlatform();
    GlobalAudioplayersPlatformInterface.instance =
        _TestGlobalAudioplayersPlatform();
  });

  tearDownAll(() async {
    await fontServer.close(force: true);
    if (rootDir.existsSync()) {
      try {
        rootDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    AudioplayersPlatformInterface.instance = _TestAudioplayersPlatform();
    GlobalAudioplayersPlatformInterface.instance =
        _TestGlobalAudioplayersPlatform();

    if (docsDir.existsSync()) {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    }

    docsDir = Directory(p.join(rootDir.path, 'docs_${uuid.v4()}'))
      ..createSync(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async => docsDir.path,
    );

    cacheDir = Directory(p.join(rootDir.path, 'cache_${uuid.v4()}'))
      ..createSync(recursive: true);
    backupDir = Directory(p.join(rootDir.path, 'backups_${uuid.v4()}'))
      ..createSync(recursive: true);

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
    identityRepo = SqliteUserIdentityRepository(dbService: dbService);
    notesRepo = SqliteNotesRepository(dbService: dbService);
    foldersRepo = SqliteFoldersRepository(dbService: dbService);
    backupEngine = BackupEngine(
      dbService: dbService,
      sessionManager: sessionManager,
    );
    restoreEngine = RestoreEngine(
      dbService: dbService,
      sessionManager: sessionManager,
      backupEngine: backupEngine,
    );
  });

  Future<String> setupUser() async {
    final userId = await identityRepo.createCanonicalUserWithIdentity(
      provider: 'google',
      providerUserId: 'sub_${uuid.v4()}',
      email: 'p01@example.com',
      displayName: 'P0-1 QA',
    );
    await sessionManager.saveSession(
      userId: userId,
      sessionType: SessionType.google,
      accessToken: 'tok_p01',
    );
    return userId;
  }

  Widget wrapEditor(NotesProvider provider, Widget child) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<NotesProvider>.value(value: provider),
      ],
      child: MaterialApp(home: child),
    );
  }

  Future<void> pumpBounded(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }

  Future<void> openAttachImageSheet(WidgetTester tester) async {
    final attachCategory = find.byTooltip('Attachments and Links');
    expect(attachCategory, findsOneWidget);
    await tester.tap(attachCategory);
    await pumpBounded(tester);

    final attachImageBtn = find.byTooltip('Attach Image');
    expect(attachImageBtn, findsOneWidget);
    await tester.tap(attachImageBtn);
    await pumpBounded(tester);
  }

  Future<void> runWithFonts(
    WidgetTester tester,
    Future<void> Function() action,
  ) async {
    await HttpOverrides.runZoned(
      action,
      createHttpClient: (_) => _LoopbackFontHttpClient(fontServer.port),
    );
    await tester.pump(const Duration(seconds: 11));
  }

  Future<void> saveAndPopEditor(WidgetTester tester) async {
    await tester.tap(find.byType(QuickNotesLiquidGlassBackButton));
    await tester.pump();
    await tester.runAsync(() async {
      await Future.delayed(const Duration(milliseconds: 350));
    });
    await pumpBounded(tester);
  }

  group('P0-1 Android Image Persistence & Legacy Compatibility', () {
    testWidgets(
      '1 & 4. Gallery image persistence copies cache file to <appDocs>/images/ and survives OS cache wipe + backup',
      (tester) async => runWithFonts(tester, () async {
        late String userId;
        await tester.runAsync(() async {
          userId = await setupUser();
        });

        final cachedGalleryFile = File(p.join(cacheDir.path, '1000142439.png'))
          ..writeAsBytesSync(base64Decode(_valid1x1PngBase64));

        final fakePicker = _FakeImagePicker()
          ..galleryMultiPaths = [cachedGalleryFile.path];
        final provider = NotesProvider(
          notesRepository: notesRepo,
          foldersRepository: foldersRepo,
        );

        await tester.pumpWidget(
          wrapEditor(
            provider,
            Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.of(ctx).push(
                      MaterialPageRoute(
                        builder: (_) =>
                            NoteEditorScreen(imagePicker: fakePicker),
                      ),
                    );
                  },
                  child: const Text('New'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('New'));
        await pumpBounded(tester);

        final titleField = tester.widget<TextField>(
          find.byWidgetPredicate(
            (w) => w is TextField && w.decoration?.hintText == 'Title',
          ),
        );
        titleField.controller!.text = 'Gallery Persisted Note';
        titleField.onChanged?.call('Gallery Persisted Note');
        await tester.pump();

        await openAttachImageSheet(tester);
        await tester.tap(find.text('System Gallery'));
        await tester.pump();
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 300));
        });
        await pumpBounded(tester);

        expect(fakePicker.pickMultiImageCalls, equals(1));
        final persistedFile =
            File(p.join(docsDir.path, 'images', '1000142439.png'));
        expect(persistedFile.existsSync(), isTrue);

        await saveAndPopEditor(tester);

        late List<Note> savedNotes;
        late final dynamic bkpRes;
        await tester.runAsync(() async {
          savedNotes = await notesRepo.getNotes();
          // Wipe volatile OS cache directory completely before creating backup
          cacheDir.deleteSync(recursive: true);
          bkpRes = await backupEngine.createBackup(
            customBackupDir: backupDir,
            customDocumentsDir: docsDir,
          );
        });

        expect(savedNotes.length, equals(1));
        expect(savedNotes.first.userId, equals(userId));
        expect(savedNotes.first.content, contains(p.join('images', '1000142439.png')));
        expect(savedNotes.first.content, isNot(contains(cacheDir.path)));
        expect(cachedGalleryFile.existsSync(), isFalse);
        expect(bkpRes.success, isTrue, reason: bkpRes.error);
        expect(bkpRes.attachmentCount, equals(1));
      }),
    );

    testWidgets(
      '2. Camera image persistence copies captured photo out of volatile cache into <appDocs>/images/',
      (tester) async => runWithFonts(tester, () async {
        await tester.runAsync(() async {
          await setupUser();
        });

        final cachedCameraFile = File(p.join(cacheDir.path, 'cam_shot.jpg'))
          ..writeAsBytesSync(const [0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02]);

        final fakePicker = _FakeImagePicker()
          ..cameraPath = cachedCameraFile.path;
        final provider = NotesProvider(
          notesRepository: notesRepo,
          foldersRepository: foldersRepo,
        );

        await tester.pumpWidget(
          wrapEditor(
            provider,
            Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.of(ctx).push(
                      MaterialPageRoute(
                        builder: (_) =>
                            NoteEditorScreen(imagePicker: fakePicker),
                      ),
                    );
                  },
                  child: const Text('New'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('New'));
        await pumpBounded(tester);

        final titleField = tester.widget<TextField>(
          find.byWidgetPredicate(
            (w) => w is TextField && w.decoration?.hintText == 'Title',
          ),
        );
        titleField.controller!.text = 'Camera Persisted Note';
        titleField.onChanged?.call('Camera Persisted Note');
        await tester.pump();

        await openAttachImageSheet(tester);
        await tester.tap(find.text('Camera'));
        await tester.pump();
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 300));
        });
        await pumpBounded(tester);

        expect(fakePicker.pickImageCalls, equals([ImageSource.camera]));
        expect(
          File(p.join(docsDir.path, 'images', 'cam_shot.jpg')).existsSync(),
          isTrue,
        );

        await saveAndPopEditor(tester);

        late final dynamic bkpRes;
        await tester.runAsync(() async {
          cacheDir.deleteSync(recursive: true);
          bkpRes = await backupEngine.createBackup(
            customBackupDir: backupDir,
            customDocumentsDir: docsDir,
          );
        });
        expect(bkpRes.success, isTrue, reason: bkpRes.error);
        expect(bkpRes.attachmentCount, equals(1));
      }),
    );

    testWidgets(
      '3. Replace-image persistence copies replacement Gallery and Camera photos into <appDocs>/images/',
      (tester) async => runWithFonts(tester, () async {
        final initialPersisted = File(p.join(docsDir.path, 'images', 'orig.png'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(base64Decode(_valid1x1PngBase64));

        late Note existingNote;
        await tester.runAsync(() async {
          final userId = await setupUser();
          existingNote = Note(
            id: 'n_replace_p01',
            userId: userId,
            title: 'Replace Note',
            content: '![Image](file://${initialPersisted.path}?width=300)',
            tags: const [],
            attachments: const [],
            createdAt: DateTime.utc(2026, 7, 1),
            updatedAt: DateTime.utc(2026, 7, 1),
            colorValue: 0xFFFFFFFF,
          );
          await notesRepo.insertNote(existingNote);
        });

        final replacementGallery =
            File(p.join(cacheDir.path, 'replace_gal.png'))
              ..writeAsBytesSync(base64Decode(_valid1x1PngBase64));
        final replacementCamera =
            File(p.join(cacheDir.path, 'replace_cam.jpg'))
              ..writeAsBytesSync(const [0xFF, 0xD8, 0xFF, 0xE0, 0x09, 0x0A]);

        final fakePicker = _FakeImagePicker()
          ..gallerySinglePath = replacementGallery.path
          ..cameraPath = replacementCamera.path;
        final provider = NotesProvider(
          notesRepository: notesRepo,
          foldersRepository: foldersRepo,
        );

        await tester.pumpWidget(
          wrapEditor(
            provider,
            Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.of(ctx).push(
                      MaterialPageRoute(
                        builder: (_) => NoteEditorScreen(
                          note: existingNote,
                          imagePicker: fakePicker,
                        ),
                      ),
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await pumpBounded(tester);

        final sde = tester.widget<NewSingleDocumentEditor>(
          find.byType(NewSingleDocumentEditor),
        );
        final imgIdx = sde.controller.styledChars
            .indexWhere((c) => c.char == '\uFFFC' && c.style.imageUrl != null);
        expect(imgIdx, isNonNegative);

        // Replace via System Gallery
        sde.controller.onReplaceImage!.call(imgIdx);
        await pumpBounded(tester);
        expect(find.text('Replace Photo'), findsOneWidget);
        await tester.tap(find.text('System Gallery'));
        await tester.pump();
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 250));
        });
        await pumpBounded(tester);
        expect(
          File(p.join(docsDir.path, 'images', 'replace_gal.png')).existsSync(),
          isTrue,
        );
        expect(
          sde.controller.styledChars[imgIdx].style.imageUrl,
          contains('replace_gal.png'),
        );

        // Replace via Camera
        sde.controller.onReplaceImage!.call(imgIdx);
        await pumpBounded(tester);
        await tester.tap(find.text('Camera'));
        await tester.pump();
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 250));
        });
        await pumpBounded(tester);
        expect(
          File(p.join(docsDir.path, 'images', 'replace_cam.jpg')).existsSync(),
          isTrue,
        );
        expect(
          sde.controller.styledChars[imgIdx].style.imageUrl,
          contains('replace_cam.jpg'),
        );

        await saveAndPopEditor(tester);

        late final dynamic bkpRes;
        await tester.runAsync(() async {
          cacheDir.deleteSync(recursive: true);
          bkpRes = await backupEngine.createBackup(
            customBackupDir: backupDir,
            customDocumentsDir: docsDir,
          );
        });
        expect(bkpRes.success, isTrue, reason: bkpRes.error);
        expect(bkpRes.attachmentCount, equals(1));
      }),
    );

    test(
      '5 & 6. Backup and restore with one persisted image (exact bytes restored even after cache & docs wipe)',
      () async {
        final userId = await setupUser();
        final cachedBytes = List<int>.from(base64Decode(_valid1x1PngBase64))
          ..addAll([0x01, 0x02, 0x03, 0x04]);
        final cachedImg = File(p.join(cacheDir.path, '1000142439.png'))
          ..writeAsBytesSync(cachedBytes);

        final persistedPath = await StorageService.persistImageFile(
          cachedImg.path,
          customDocumentsDir: docsDir,
        );
        expect(p.dirname(persistedPath), equals(p.join(docsDir.path, 'images')));

        // Different bytes sharing the same basename must NOT clobber the existing file
        final collidingImg = File(p.join(cacheDir.path, 'dup', '1000142439.png'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(const [0x89, 0x50, 0x4E, 0x47, 0x99]);
        final disambiguatedPath = await StorageService.persistImageFile(
          collidingImg.path,
          customDocumentsDir: docsDir,
        );
        expect(disambiguatedPath, isNot(equals(persistedPath)));
        expect(File(persistedPath).readAsBytesSync(), equals(cachedBytes));

        // Clear OS cache cleanly before creating backup
        cacheDir.deleteSync(recursive: true);

        await notesRepo.insertNote(Note(
          id: 'n_single_img_rt',
          userId: userId,
          title: 'Persisted Image Note',
          content: '![Image](file://$persistedPath?width=300)',
          tags: const [],
          attachments: [
            {'id': 'att_1', 'path': persistedPath}
          ],
          createdAt: DateTime.utc(2026, 7, 2),
          updatedAt: DateTime.utc(2026, 7, 2),
          colorValue: 0xFFFFFFFF,
        ));

        final bkpRes = await backupEngine.createBackup(
          customBackupDir: backupDir,
          customDocumentsDir: docsDir,
        );
        expect(bkpRes.success, isTrue, reason: bkpRes.error);
        expect(bkpRes.attachmentCount, equals(1));

        // Simulate wipe/reinstall: delete local notes and persistent images directory
        final db = await dbService.database;
        await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);
        Directory(p.join(docsDir.path, 'images')).deleteSync(recursive: true);
        expect(File(persistedPath).existsSync(), isFalse);

        final restoreRes = await restoreEngine.restoreFromBackup(
          backupFilePath: bkpRes.filePath!,
          customDocumentsDir: docsDir,
        );
        expect(restoreRes.success, isTrue, reason: restoreRes.error?.message);
        expect(restoreRes.noteCount, equals(1));
        expect(restoreRes.attachmentCount, equals(1));

        final restoredImg = File(p.join(docsDir.path, 'images', '1000142439.png'));
        expect(restoredImg.existsSync(), isTrue);
        expect(restoredImg.readAsBytesSync(), equals(cachedBytes));
      },
    );

    test(
      'Compat. BackupEngine still resolves valid legacy notes in docs root, images/, attachments/, and cache/',
      () async {
        final userId = await setupUser();

        final fRoot = File(p.join(docsDir.path, 'legacy_root.png'))
          ..writeAsBytesSync(const [1, 2, 3]);
        final fImages = File(p.join(docsDir.path, 'images', 'legacy_img.png'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(const [4, 5, 6]);
        final fAtts =
            File(p.join(docsDir.path, 'attachments', 'legacy_att.png'))
              ..createSync(recursive: true)
              ..writeAsBytesSync(const [7, 8, 9]);
        final fCache = File(p.join(cacheDir.path, 'legacy_cache.png'))
          ..writeAsBytesSync(const [10, 11, 12]);

        await notesRepo.insertNote(Note(
          id: 'n_legacy_all',
          userId: userId,
          title: 'Legacy Mixed Paths',
          content:
              '![r](file://${fRoot.path}) ![i](file://${fImages.path}) '
              '![a](file://${fAtts.path}) ![c](file://${fCache.path}?width=300)',
          tags: const [],
          attachments: const [],
          createdAt: DateTime.utc(2026, 7, 3),
          updatedAt: DateTime.utc(2026, 7, 3),
          colorValue: 0xFFFFFFFF,
        ));

        final bkpRes = await backupEngine.createBackup(
          customBackupDir: backupDir,
          customDocumentsDir: docsDir,
        );
        expect(bkpRes.success, isTrue, reason: bkpRes.error);
        expect(bkpRes.attachmentCount, equals(4));
      },
    );
  });
}
