import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/repositories/user_identity_repository.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_format.dart';
import 'package:quick_notes/services/backup/backup_integrity.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_serializer.dart';
import 'package:quick_notes/services/backup/backup_validation_result.dart';
import 'package:quick_notes/services/backup/backup_validator.dart';
import 'package:quick_notes/services/backup/drive_storage_exception.dart';
import 'package:quick_notes/services/backup/google_drive_backup_service.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/zip_encoder.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';

class _StoredFile {
  final String id;
  final String name;
  final String mimeType;
  final List<String> parents;
  final Map<String, String> appProperties;
  final List<int> bytes;
  final DateTime createdTime;

  _StoredFile({
    required this.id,
    required this.name,
    required this.mimeType,
    required this.parents,
    required this.appProperties,
    required this.bytes,
    required this.createdTime,
  });

  bool get isFolder => mimeType == 'application/vnd.google-apps.folder';
}

class _P04LoopbackDriveServer {
  late final HttpServer _server;
  final Map<String, _StoredFile> entries = {};
  int _seq = 1;
  bool corruptNextDownload = false;

  int get port => _server.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> stop() async => _server.close(force: true);

  String seedFolder({required String name, required String parentId}) {
    final existing = entries.values.where(
      (e) => e.isFolder && e.name == name && e.parents.contains(parentId),
    );
    if (existing.isNotEmpty) return existing.first.id;
    final id = 'fld_${_seq++}';
    entries[id] = _StoredFile(
      id: id,
      name: name,
      mimeType: 'application/vnd.google-apps.folder',
      parents: [parentId],
      appProperties: {},
      bytes: const [],
      createdTime: DateTime.now().toUtc(),
    );
    return id;
  }

  void seedFile({
    required String id,
    required String name,
    required String parentId,
    required List<int> bytes,
    required Map<String, String> appProperties,
    DateTime? createdTime,
  }) {
    entries[id] = _StoredFile(
      id: id,
      name: name,
      mimeType: 'application/octet-stream',
      parents: [parentId],
      appProperties: Map<String, String>.from(appProperties),
      bytes: List<int>.from(bytes),
      createdTime: (createdTime ?? DateTime.now()).toUtc(),
    );
  }

  Future<void> _handle(HttpRequest req) async {
    final bodyBytes = await req.fold<List<int>>([], (a, b) => a..addAll(b));
    final path = req.uri.path;

    if (req.method == 'POST' && path == '/upload/drive/v3/files') {
      final boundary =
          ContentType.parse(req.headers.contentType.toString()).parameters['boundary']!;
      final parsed = _parseMultipart(bodyBytes, boundary);
      final meta = jsonDecode(parsed.$1) as Map<String, dynamic>;
      final id = 'drv_${_seq++}';
      final now = DateTime.now().toUtc();
      entries[id] = _StoredFile(
        id: id,
        name: meta['name'] as String,
        mimeType: meta['mimeType'] as String? ?? 'application/octet-stream',
        parents: (meta['parents'] as List).cast<String>(),
        appProperties: Map<String, String>.from(meta['appProperties'] as Map),
        bytes: parsed.$2,
        createdTime: now,
      );
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'id': id, 'name': meta['name']}));
      await req.response.close();
      return;
    }

    if (req.method == 'POST' && path == '/drive/v3/files') {
      final meta = jsonDecode(utf8.decode(bodyBytes)) as Map<String, dynamic>;
      final id = 'fld_${_seq++}';
      entries[id] = _StoredFile(
        id: id,
        name: meta['name'] as String,
        mimeType: meta['mimeType'] as String,
        parents: (meta['parents'] as List).cast<String>(),
        appProperties: {},
        bytes: const [],
        createdTime: DateTime.now().toUtc(),
      );
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'id': id, 'name': meta['name']}));
      await req.response.close();
      return;
    }

    if (req.method == 'GET' && path == '/drive/v3/files') {
      final q = req.uri.queryParameters['q'] ?? '';
      final files = entries.values.where((e) {
        if (q.contains("mimeType = 'application/vnd.google-apps.folder'")) {
          if (!e.isFolder) return false;
          final nameMatch = RegExp(r"name = '([^']+)'").firstMatch(q)?.group(1);
          final parentMatch = RegExp(r"'([^']+)' in parents").firstMatch(q)?.group(1);
          return (nameMatch == null || e.name == nameMatch) &&
              (parentMatch == null || e.parents.contains(parentMatch));
        }
        if (q.contains("mimeType != 'application/vnd.google-apps.folder'")) {
          final parentMatch = RegExp(r"'([^']+)' in parents").firstMatch(q)?.group(1);
          return !e.isFolder && (parentMatch == null || e.parents.contains(parentMatch));
        }
        return true;
      }).map((e) {
        if (e.isFolder) return {'id': e.id, 'name': e.name};
        return {
          'id': e.id,
          'name': e.name,
          'size': e.bytes.length.toString(),
          'createdTime': e.createdTime.toIso8601String(),
          'modifiedTime': e.createdTime.toIso8601String(),
          'appProperties': e.appProperties,
        };
      }).toList();
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'files': files}));
      await req.response.close();
      return;
    }

    if (req.method == 'GET' && path.startsWith('/drive/v3/files/')) {
      final id = path.substring('/drive/v3/files/'.length);
      final file = entries[id];
      if (file == null) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      if (req.uri.queryParameters['alt'] == 'media') {
        final outBytes = List<int>.from(file.bytes);
        if (corruptNextDownload && outBytes.isNotEmpty) {
          corruptNextDownload = false;
          outBytes[0] = outBytes[0] ^ 0x01;
        }
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.binary
          ..add(outBytes);
        await req.response.close();
        return;
      }
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'id': file.id, 'appProperties': file.appProperties}));
      await req.response.close();
      return;
    }

    req.response.statusCode = 404;
    await req.response.close();
  }

  (String, List<int>) _parseMultipart(List<int> body, String boundary) {
    final delim = utf8.encode('--$boundary');
    final crlfcrlf = [13, 10, 13, 10];
    int indexOf(List<int> src, List<int> pat, int start) {
      for (var i = start; i <= src.length - pat.length; i++) {
        var ok = true;
        for (var j = 0; j < pat.length; j++) {
          if (src[i + j] != pat[j]) {
            ok = false;
            break;
          }
        }
        if (ok) return i;
      }
      return -1;
    }

    final p1 = indexOf(body, delim, 0);
    final h1End = indexOf(body, crlfcrlf, p1 + delim.length) + 4;
    final p2 = indexOf(body, delim, h1End);
    final metaStr = utf8.decode(body.sublist(h1End, p2 - 2));
    final h2End = indexOf(body, crlfcrlf, p2 + delim.length) + 4;
    final p3 = indexOf(body, delim, h2End);
    final media = body.sublist(h2End, p3 - 2);
    return (metaStr, media);
  }
}

class _P04HttpOverrides extends HttpOverrides {}

class _P04LoopbackHttpClient implements HttpClient {
  final int targetPort;
  final HttpClient _inner = HttpOverrides.runWithHttpOverrides(
    () => HttpClient()..idleTimeout = const Duration(milliseconds: 100),
    _P04HttpOverrides(),
  );
  _P04LoopbackHttpClient(this.targetPort);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    final rewritten = Uri(
      scheme: 'http',
      host: InternetAddress.loopbackIPv4.address,
      port: targetPort,
      path: url.path,
      queryParameters: url.queryParameters.isEmpty ? null : url.queryParameters,
    );
    return _inner.openUrl(method, rewritten);
  }

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeGoogleAuthClient implements GoogleSignInAuthorizationClient {
  @override
  Future<GoogleSignInClientAuthorization?> authorizationForScopes(
    List<String> scopes,
  ) async =>
      const GoogleSignInClientAuthorization(accessToken: 'ya29.p04_valid_token');

  @override
  Future<GoogleSignInClientAuthorization> authorizeScopes(
    List<String> scopes,
  ) async =>
      const GoogleSignInClientAuthorization(accessToken: 'ya29.p04_valid_token');

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    bool promptIfNecessary = false,
  }) async =>
      {'Authorization': 'Bearer ya29.p04_valid_token'};

  @override
  Future<GoogleSignInServerAuthorization?> authorizeServer(
    List<String> scopes,
  ) async =>
      null;

  @override
  Future<void> clearAuthorizationToken({required String accessToken}) async {}
}

class _FakeGoogleSignIn implements GoogleSignIn {
  final _FakeGoogleAuthClient _authClient = _FakeGoogleAuthClient();

  @override
  GoogleSignInAuthorizationClient get authorizationClient => _authClient;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Builds a faithful pre-P0-4 legacy `.qnb` byte payload without a `hashAlgorithm`
/// key in `manifest.json` and signed strictly with legacy `_LegacyPreP04Sha256`.
List<int> _buildLegacyPreP04ArchiveBytes({
  required String providerUserId,
  required List<Folder> folders,
  required List<Note> notes,
  required List<TaskItem> tasks,
  required Map<String, List<int>> attachments,
}) {
  final foldersBytes = utf8.encode(BackupSerializer.serializeFolders(folders));
  final notesBytes = utf8.encode(BackupSerializer.serializeNotes(notes));
  final tasksBytes = utf8.encode(BackupSerializer.serializeTasks(tasks));

  final checksums = <String, String>{
    BackupFormat.foldersDataFileName:
        BackupIntegrity.legacyPreP04Sha256Bytes(foldersBytes),
    BackupFormat.notesDataFileName:
        BackupIntegrity.legacyPreP04Sha256Bytes(notesBytes),
    BackupFormat.tasksDataFileName:
        BackupIntegrity.legacyPreP04Sha256Bytes(tasksBytes),
  };
  for (final e in attachments.entries) {
    checksums[e.key] = BackupIntegrity.legacyPreP04Sha256Bytes(e.value);
  }

  final unsignedManifest = BackupManifest(
    formatVersion: BackupFormat.formatVersion,
    backupId: 'bkp_legacy_pre_p04_001',
    createdAt: DateTime.utc(2026, 1, 15, 10, 30, 0),
    databaseSchemaVersion: BackupFormat.databaseSchemaVersion,
    hashAlgorithm: null, // Explicitly omitted key in pre-P0-4 JSON
    identity: BackupManifestIdentity(
      provider: 'google',
      providerUserIdHash:
          BackupIntegrity.legacyPreP04Sha256String(providerUserId),
      email: 'p04@example.com',
    ),
    contents: BackupContentCounts(
      folders: folders.length,
      notes: notes.length,
      tasks: tasks.length,
      attachments: attachments.length,
    ),
    checksums: checksums,
  );

  // Sanity guard: legacy manifest map must NOT contain hashAlgorithm key
  assert(!unsignedManifest.toMap().containsKey('hashAlgorithm'));
  checksums['manifest'] = unsignedManifest.computeManifestChecksum();

  final signedManifest = BackupManifest(
    formatVersion: unsignedManifest.formatVersion,
    backupId: unsignedManifest.backupId,
    createdAt: unsignedManifest.createdAt,
    databaseSchemaVersion: unsignedManifest.databaseSchemaVersion,
    hashAlgorithm: null,
    identity: unsignedManifest.identity,
    contents: unsignedManifest.contents,
    checksums: checksums,
  );

  return ZipEncoder.encode([
    ZipInputEntry(
      name: BackupFormat.manifestFileName,
      bytes: utf8.encode(signedManifest.toJsonString()),
    ),
    ZipInputEntry(name: BackupFormat.foldersDataFileName, bytes: foldersBytes),
    ZipInputEntry(name: BackupFormat.notesDataFileName, bytes: notesBytes),
    ZipInputEntry(name: BackupFormat.tasksDataFileName, bytes: tasksBytes),
    for (final e in attachments.entries)
      ZipInputEntry(name: e.key, bytes: e.value),
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DatabaseService dbService;
  late SessionManager sessionManager;
  late SqliteUserIdentityRepository identityRepo;
  late SqliteFoldersRepository foldersRepo;
  late SqliteNotesRepository notesRepo;
  late SqliteTasksRepository tasksRepo;
  late BackupEngine backupEngine;
  late RestoreEngine restoreEngine;

  late Directory workDir;
  late Directory backupDir;
  late Directory docsDir;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => '.',
    );
    final secureStore = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        if (call.method == 'write') {
          secureStore[args['key'] as String] = args['value'] as String;
        } else if (call.method == 'read') {
          return secureStore[args['key'] as String];
        } else if (call.method == 'delete') {
          secureStore.remove(args['key'] as String);
        }
        return null;
      },
    );
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    workDir = Directory.systemTemp.createTempSync('quicknotes_p04_');
    backupDir = Directory(p.join(workDir.path, 'backups'))..createSync();
    docsDir = Directory(p.join(workDir.path, 'docs'))..createSync();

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
    await sessionManager.init();
    identityRepo = SqliteUserIdentityRepository(dbService: dbService);
    foldersRepo = SqliteFoldersRepository(dbService: dbService);
    notesRepo = SqliteNotesRepository(dbService: dbService);
    tasksRepo = SqliteTasksRepository(dbService: dbService);
    backupEngine =
        BackupEngine(dbService: dbService, sessionManager: sessionManager);
    restoreEngine = RestoreEngine(
      dbService: dbService,
      sessionManager: sessionManager,
      backupEngine: backupEngine,
    );
  });

  tearDown(() {
    if (workDir.existsSync()) {
      workDir.deleteSync(recursive: true);
    }
  });

  Future<String> setupGoogleUser({String providerUserId = 'google_sub_p04'}) async {
    final userId = await identityRepo.createCanonicalUserWithIdentity(
      provider: 'google',
      providerUserId: providerUserId,
      email: 'p04@example.com',
      displayName: 'P0-4 User',
    );
    await sessionManager.saveSession(
      userId: userId,
      sessionType: SessionType.google,
      accessToken: 'ya29.p04_valid_token',
      idToken: 'eyJ.p04.id_token',
    );
    return userId;
  }

  Future<(String userId, File qnbFile, List<int> imgBytes)>
      createBackupWithAttachment({
    String providerUserId = 'google_sub_p04',
  }) async {
    final userId = await setupGoogleUser(providerUserId: providerUserId);
    final now = DateTime.utc(2026, 6, 1, 12, 0, 0);
    await foldersRepo.insertFolder(
      Folder(id: 'f_1', userId: userId, name: 'Work', createdAt: now, updatedAt: now),
    );
    final imgBytes = List<int>.generate(256, (i) => (i * 17 + 3) & 0xFF);
    final attPath = p.join(docsDir.path, 'att_photo.png');
    File(attPath).writeAsBytesSync(imgBytes);
    await notesRepo.insertNote(
      Note(
        id: 'n_1',
        userId: userId,
        folderId: 'f_1',
        title: 'SHA-256 Audit Note',
        content: 'Body ![pic](attachment://att_photo.png)',
        tags: const ['qa'],
        attachments: [
          {'id': 'a_1', 'path': attPath, 'type': 'image'}
        ],
        createdAt: now,
        updatedAt: now,
        colorValue: 0,
      ),
    );
    await tasksRepo.insertTask(
      TaskItem(
        id: 't_1',
        userId: userId,
        folderId: 'f_1',
        title: 'Verify SHA-256',
        dueDate: now.add(const Duration(days: 1)),
        priority: 'High',
        status: TaskStatus.waiting,
        createdAt: now,
        updatedAt: now,
      ),
    );
    final res = await backupEngine.createBackup(
      customBackupDir: backupDir,
      customDocumentsDir: docsDir,
    );
    expect(res.success, isTrue);
    return (userId, File(res.filePath!), imgBytes);
  }

  group('P0-4 Standards-Compliant SHA-256 & Legacy Compatibility', () {
    test('1. NIST FIPS 180-4 SHA-256 test vectors match BackupIntegrity.sha256Bytes/String', () {
      expect(
        BackupIntegrity.sha256String(''),
        equals('e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'),
      );
      expect(
        BackupIntegrity.sha256String('abc'),
        equals('ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'),
      );
      expect(
        BackupIntegrity.sha256String(
            'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'),
        equals('248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1'),
      );
      final binary = [0x00, 0x01, 0x7F, 0x80, 0xFE, 0xFF];
      expect(
        BackupIntegrity.sha256Bytes(binary),
        equals(crypto.sha256.convert(binary).toString()),
      );
      // Long multi-block NIST vector: 1,000,000 repetitions of 'a'
      final millionA = List<int>.filled(1000000, 0x61);
      expect(
        BackupIntegrity.sha256Bytes(millionA),
        equals('cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0'),
      );
      // Verify historical legacy hasher remains distinct and explicitly scoped
      expect(
        BackupIntegrity.legacyPreP04Sha256String('abc'),
        isNot(equals('ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')),
      );
    });

    test('2 & 3. Newly created .qnb backup records hashAlgorithm=sha256, standard NIST digests, and passes validation/restore', () async {
      final (userId, qnbFile, imgBytes) = await createBackupWithAttachment();
      final qnbBytes = qnbFile.readAsBytesSync();
      final archiveInput = BackupArchiveInput.fromZipBytes(qnbBytes);

      final manifestMap = jsonDecode(
        archiveInput.getFileString(BackupFormat.manifestFileName)!,
      ) as Map<String, dynamic>;
      expect(manifestMap['hashAlgorithm'], equals('sha256'));

      final manifest = BackupManifest.fromMap(manifestMap);
      expect(manifest.isStandardSha256, isTrue);
      expect(manifest.isLegacyHashFormat, isFalse);
      expect(
        manifest.identity.providerUserIdHash,
        equals(crypto.sha256.convert(utf8.encode('google_sub_p04')).toString()),
      );

      for (final fileKey in [
        BackupFormat.foldersDataFileName,
        BackupFormat.notesDataFileName,
        BackupFormat.tasksDataFileName,
        'attachments/att_photo.png',
      ]) {
        expect(
          manifest.checksums[fileKey],
          equals(crypto.sha256.convert(archiveInput.getFileBytes(fileKey)!).toString()),
        );
      }

      // Fresh wipe & restore
      final db = await dbService.database;
      await db.delete('notes');
      await db.delete('folders');
      await db.delete('tasks');
      File(p.join(docsDir.path, 'att_photo.png')).deleteSync();

      final restoreResult = await restoreEngine.restoreFromBackup(
        backupFilePath: qnbFile.path,
        customDocumentsDir: docsDir,
      );
      expect(restoreResult.success, isTrue);
      expect((await notesRepo.getNotes()).length, equals(1));
      expect(
        File(p.join(docsDir.path, 'att_photo.png')).readAsBytesSync(),
        equals(imgBytes),
      );
    });

    test('4. Tampered attachment in new backup fails validation cleanly', () async {
      final (_, qnbFile, _) = await createBackupWithAttachment();
      final archive = BackupArchiveInput.fromZipBytes(qnbFile.readAsBytesSync());
      final attBytes = List<int>.from(archive.entries['attachments/att_photo.png']!);
      attBytes[0] = attBytes[0] ^ 0xFF;
      archive.entries['attachments/att_photo.png'] = attBytes;

      final res = await BackupValidator.validate(archiveInput: archive);
      expect(res.isValid, isFalse);
      expect(
        res.errors.any((e) =>
            e.type == BackupValidationErrorType.checksumMismatch &&
            e.targetPath == 'attachments/att_photo.png'),
        isTrue,
      );
    });

    test('5. Tampered manifest field in new backup fails self-checksum validation', () async {
      final (_, qnbFile, _) = await createBackupWithAttachment();
      final archive = BackupArchiveInput.fromZipBytes(qnbFile.readAsBytesSync());
      final manifestMap = jsonDecode(
        archive.getFileString(BackupFormat.manifestFileName)!,
      ) as Map<String, dynamic>;
      manifestMap['appVersion'] = '9.9.9+99';
      archive.entries[BackupFormat.manifestFileName] =
          utf8.encode(jsonEncode(manifestMap));

      final res = await BackupValidator.validate(archiveInput: archive);
      expect(res.isValid, isFalse);
      expect(
        res.errors.any((e) =>
            e.type == BackupValidationErrorType.checksumMismatch &&
            e.targetPath == BackupFormat.manifestFileName),
        isTrue,
      );
    });

    test('6. Tampered payload JSON (data/notes.json) in new backup fails validation', () async {
      final (_, qnbFile, _) = await createBackupWithAttachment();
      final archive = BackupArchiveInput.fromZipBytes(qnbFile.readAsBytesSync());
      final origNotes = utf8.decode(archive.entries[BackupFormat.notesDataFileName]!);
      archive.entries[BackupFormat.notesDataFileName] =
          utf8.encode(origNotes.replaceFirst('SHA-256 Audit Note', 'Tampered Title'));

      final res = await BackupValidator.validate(archiveInput: archive);
      expect(res.isValid, isFalse);
      expect(
        res.errors.any((e) =>
            e.type == BackupValidationErrorType.checksumMismatch &&
            e.targetPath == BackupFormat.notesDataFileName),
        isTrue,
      );
    });

    test('7. Corrupted .qnb ZIP archive fails restore cleanly', () async {
      final (_, qnbFile, _) = await createBackupWithAttachment();
      final bytes = qnbFile.readAsBytesSync();
      final corrupted = File(p.join(backupDir.path, 'corrupt.qnb'));
      corrupted.writeAsBytesSync(bytes.sublist(0, bytes.length ~/ 2));

      final res = await restoreEngine.restoreFromBackup(
        backupFilePath: corrupted.path,
        customDocumentsDir: docsDir,
      );
      expect(res.success, isFalse);
    });

    test('8. Malformed, empty, missing, non-hex, wrong-length, or unsupported hashAlgorithm fail closed', () async {
      final (_, qnbFile, _) = await createBackupWithAttachment();
      final baseBytes = qnbFile.readAsBytesSync();

      // Malformed / non-64-hex / uppercase / empty checksum entries
      for (final badDigest in ['', 'abc', 'z' * 64, 'A' * 64, '0' * 63, '0' * 65]) {
        final archive = BackupArchiveInput.fromZipBytes(baseBytes);
        final manifestMap = jsonDecode(
          archive.getFileString(BackupFormat.manifestFileName)!,
        ) as Map<String, dynamic>;
        final checksums =
            Map<String, dynamic>.from(manifestMap['checksums'] as Map);
        checksums[BackupFormat.notesDataFileName] = badDigest;
        manifestMap['checksums'] = checksums;
        archive.entries[BackupFormat.manifestFileName] =
            utf8.encode(jsonEncode(manifestMap));

        final res = await BackupValidator.validate(archiveInput: archive);
        expect(res.isValid, isFalse, reason: 'Bad digest "$badDigest" must fail');
      }

      // Missing manifest self-checksum and malformed manifest self-checksum
      for (final badManifestChk in [null, '', 'not_hex']) {
        final archive = BackupArchiveInput.fromZipBytes(baseBytes);
        final manifestMap = jsonDecode(
          archive.getFileString(BackupFormat.manifestFileName)!,
        ) as Map<String, dynamic>;
        final checksums =
            Map<String, dynamic>.from(manifestMap['checksums'] as Map);
        if (badManifestChk == null) {
          checksums.remove('manifest');
        } else {
          checksums['manifest'] = badManifestChk;
        }
        manifestMap['checksums'] = checksums;
        archive.entries[BackupFormat.manifestFileName] =
            utf8.encode(jsonEncode(manifestMap));

        final res = await BackupValidator.validate(archiveInput: archive);
        expect(res.isValid, isFalse);
      }

      // Unsupported / invalid explicit hashAlgorithm values MUST fail Stage 3 (never treated as legacy)
      for (final badAlg in ['', 'md5', 'sha1', 'legacy', null, 123]) {
        final archive = BackupArchiveInput.fromZipBytes(baseBytes);
        final manifestMap = jsonDecode(
          archive.getFileString(BackupFormat.manifestFileName)!,
        ) as Map<String, dynamic>;
        manifestMap['hashAlgorithm'] = badAlg;
        archive.entries[BackupFormat.manifestFileName] =
            utf8.encode(jsonEncode(manifestMap));

        final res = await BackupValidator.validate(archiveInput: archive);
        expect(res.isValid, isFalse,
            reason: 'Explicit invalid hashAlgorithm "$badAlg" must fail closed');
        expect(
          res.errors.any((e) => e.type == BackupValidationErrorType.invalidManifest),
          isTrue,
        );
      }
    });

    test('9. Existing pre-P0-4 legacy .qnb without hashAlgorithm validates & restores cleanly, yet rejects tampering', () async {
      final userId = await setupGoogleUser();
      final now = DateTime.utc(2026, 1, 15, 10, 30, 0);
      final legacyFolder = Folder(
        id: 'f_legacy',
        userId: userId,
        name: 'Legacy Folder',
        createdAt: now,
        updatedAt: now,
      );
      final legacyImgBytes = [0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4];
      final legacyNote = Note(
        id: 'n_legacy',
        userId: userId,
        folderId: 'f_legacy',
        title: 'Legacy Pre-P04 Note',
        content: 'Image ![legacy](attachment://legacy_photo.png)',
        tags: const ['legacy'],
        attachments: const [
          {'id': 'a_leg', 'path': 'attachment://legacy_photo.png', 'type': 'image'}
        ],
        createdAt: now,
        updatedAt: now,
        colorValue: 0,
      );
      final legacyTask = TaskItem(
        id: 't_legacy',
        userId: userId,
        folderId: 'f_legacy',
        title: 'Legacy Task',
        dueDate: now,
        priority: 'None',
        status: TaskStatus.waiting,
        createdAt: now,
        updatedAt: now,
      );

      final legacyQnbBytes = _buildLegacyPreP04ArchiveBytes(
        providerUserId: 'google_sub_p04',
        folders: [legacyFolder],
        notes: [legacyNote],
        tasks: [legacyTask],
        attachments: {'attachments/legacy_photo.png': legacyImgBytes},
      );
      final legacyFile = File(p.join(backupDir.path, 'legacy_pre_p04.qnb'))
        ..writeAsBytesSync(legacyQnbBytes);

      // Validation & full restore succeed
      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: legacyFile.path,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue,
          reason: restoreRes.error?.message ?? 'Legacy archive should restore');
      expect((await foldersRepo.getFolders()).single.name,
          equals('Legacy Folder'));
      expect((await notesRepo.getNotes()).single.title,
          equals('Legacy Pre-P04 Note'));
      expect(
        File(p.join(docsDir.path, 'legacy_photo.png')).readAsBytesSync(),
        equals(legacyImgBytes),
      );

      // Tampering a legacy attachment must still fail closed
      final tamperedArchive = BackupArchiveInput.fromZipBytes(legacyQnbBytes);
      tamperedArchive.entries['attachments/legacy_photo.png'] = [9, 9, 9, 9];
      final tamperedRes = await BackupValidator.validate(
        archiveInput: tamperedArchive,
        expectedProviderUserIdHash:
            BackupIntegrity.sha256String('google_sub_p04'),
        legacyExpectedProviderUserIdHash:
            BackupIntegrity.legacyPreP04Sha256String('google_sub_p04'),
      );
      expect(tamperedRes.isValid, isFalse);
      expect(
        tamperedRes.errors.any((e) =>
            e.type == BackupValidationErrorType.checksumMismatch &&
            e.targetPath == 'attachments/legacy_photo.png'),
        isTrue,
      );
    });

    test('10. Strict isolation: new sha256 archive rejects legacy hashes/stripping & legacy archive rejects re-tagging as sha256', () async {
      final (_, newQnbFile, _) = await createBackupWithAttachment();
      final newBytes = newQnbFile.readAsBytesSync();

      // 10a. Stripping hashAlgorithm from a NEW sha256 archive -> routed to legacy verifier -> FAILS because NIST digests != legacy digests
      final strippedArchive = BackupArchiveInput.fromZipBytes(newBytes);
      final newManifestMap = jsonDecode(
        strippedArchive.getFileString(BackupFormat.manifestFileName)!,
      ) as Map<String, dynamic>;
      newManifestMap.remove('hashAlgorithm');
      strippedArchive.entries[BackupFormat.manifestFileName] =
          utf8.encode(jsonEncode(newManifestMap));

      final strippedRes = await BackupValidator.validate(
        archiveInput: strippedArchive,
        expectedProviderUserIdHash:
            BackupIntegrity.sha256String('google_sub_p04'),
        legacyExpectedProviderUserIdHash:
            BackupIntegrity.legacyPreP04Sha256String('google_sub_p04'),
      );
      expect(strippedRes.isValid, isFalse);
      expect(
        strippedRes.errors.any((e) => e.type == BackupValidationErrorType.checksumMismatch),
        isTrue,
      );

      // 10b. New backup claiming hashAlgorithm='sha256' with legacy providerUserIdHash -> FAILS identityMismatch (never accepts legacy identity)
      final legacyIdentityArchive = BackupArchiveInput.fromZipBytes(newBytes);
      final idMap = jsonDecode(
        legacyIdentityArchive.getFileString(BackupFormat.manifestFileName)!,
      ) as Map<String, dynamic>;
      idMap['identity'] = {
        'provider': 'google',
        'providerUserIdHash':
            BackupIntegrity.legacyPreP04Sha256String('google_sub_p04'),
        'email': 'p04@example.com',
      };
      final idManifestObj = BackupManifest.fromMap(idMap);
      final idChecksums = Map<String, String>.from(idManifestObj.checksums);
      idChecksums['manifest'] = idManifestObj.computeManifestChecksum();
      final resigned = BackupManifest(
        formatVersion: idManifestObj.formatVersion,
        backupId: idManifestObj.backupId,
        createdAt: idManifestObj.createdAt,
        databaseSchemaVersion: idManifestObj.databaseSchemaVersion,
        appVersion: idManifestObj.appVersion,
        hashAlgorithm: BackupFormat.standardHashAlgorithm,
        identity: idManifestObj.identity,
        contents: idManifestObj.contents,
        checksums: idChecksums,
      );
      legacyIdentityArchive.entries[BackupFormat.manifestFileName] =
          utf8.encode(resigned.toJsonString());

      final idRes = await BackupValidator.validate(
        archiveInput: legacyIdentityArchive,
        expectedProviderUserIdHash:
            BackupIntegrity.sha256String('google_sub_p04'),
        legacyExpectedProviderUserIdHash:
            BackupIntegrity.legacyPreP04Sha256String('google_sub_p04'),
      );
      expect(idRes.isValid, isFalse);
      expect(idRes.identityStatus, equals(BackupIdentityStatus.mismatch));

      // 10c. Pre-P0-4 legacy archive re-tagged with hashAlgorithm='sha256' -> FAILS checksumMismatch
      final legacyBytes = _buildLegacyPreP04ArchiveBytes(
        providerUserId: 'google_sub_p04',
        folders: [
          Folder(id: 'f_1', name: 'F', createdAt: DateTime.utc(2026, 1, 1)),
        ],
        notes: const [],
        tasks: const [],
        attachments: const {},
      );
      final retaggedArchive = BackupArchiveInput.fromZipBytes(legacyBytes);
      final legMap = jsonDecode(
        retaggedArchive.getFileString(BackupFormat.manifestFileName)!,
      ) as Map<String, dynamic>;
      legMap['hashAlgorithm'] = BackupFormat.standardHashAlgorithm;
      retaggedArchive.entries[BackupFormat.manifestFileName] =
          utf8.encode(jsonEncode(legMap));

      final retaggedRes = await BackupValidator.validate(
        archiveInput: retaggedArchive,
        expectedProviderUserIdHash:
            BackupIntegrity.sha256String('google_sub_p04'),
        legacyExpectedProviderUserIdHash:
            BackupIntegrity.legacyPreP04Sha256String('google_sub_p04'),
      );
      expect(retaggedRes.isValid, isFalse);
      expect(
        retaggedRes.errors.any((e) => e.type == BackupValidationErrorType.checksumMismatch),
        isTrue,
      );
    });

    test('11. Google Drive upload/list/download/restore preserves standard SHA-256 contract AND supports existing pre-P0-4 cloud backups', () async {
      final server = _P04LoopbackDriveServer();
      await server.start();
      try {
        final driveService = GoogleDriveBackupService(
          googleSignIn: _FakeGoogleSignIn(),
          httpClient: _P04LoopbackHttpClient(server.port),
          sessionManager: sessionManager,
        );

        // 11a. New backup upload writes standard NIST SHA-256 & hashAlgorithm='sha256'
        final (userId, newQnbFile, imgBytes) = await createBackupWithAttachment();
        final newQnbBytes = newQnbFile.readAsBytesSync();
        final newValidation = await BackupValidator.validate(
          archiveInput: BackupArchiveInput.fromZipBytes(newQnbBytes),
        );
        final uploadedMeta = await driveService.uploadBackup(
          localBackupFile: newQnbFile,
          manifest: newValidation.manifest!,
        );

        final storedNew = server.entries[uploadedMeta.remoteFileId]!;
        final expectedNist = crypto.sha256.convert(newQnbBytes).toString();
        expect(uploadedMeta.sha256Checksum, equals(expectedNist));
        expect(storedNew.appProperties['sha256Checksum'], equals(expectedNist));
        expect(storedNew.appProperties['hashAlgorithm'], equals('sha256'));
        expect(
          storedNew.appProperties['providerUserIdHash'],
          equals(crypto.sha256.convert(utf8.encode('google_sub_p04')).toString()),
        );

        // 11b. Seed an existing pre-P0-4 Drive backup (no hashAlgorithm key, legacy hashes)
        final legacyBytes = _buildLegacyPreP04ArchiveBytes(
          providerUserId: 'google_sub_p04',
          folders: [
            Folder(
              id: 'f_cloud_leg',
              userId: userId,
              name: 'Cloud Legacy Folder',
              createdAt: DateTime.utc(2026, 1, 15),
              updatedAt: DateTime.utc(2026, 1, 15),
            ),
          ],
          notes: [
            Note(
              id: 'n_cloud_leg',
              userId: userId,
              folderId: 'f_cloud_leg',
              title: 'Cloud Legacy Note',
              content: 'Pre-P0-4 backup in Drive',
              tags: const [],
              attachments: const [],
              createdAt: DateTime.utc(2026, 1, 15),
              updatedAt: DateTime.utc(2026, 1, 15),
              colorValue: 0,
            ),
          ],
          tasks: const [],
          attachments: const {},
        );
        final backupsFolderId = server.entries.values
            .firstWhere((e) => e.isFolder && e.name == 'Backups')
            .id;

        server.seedFile(
          id: 'drv_legacy_ok',
          name: 'quick_notes_backup_20260115_103000.qnb',
          parentId: backupsFolderId,
          bytes: legacyBytes,
          appProperties: {
            'backupId': 'bkp_legacy_pre_p04_001',
            'providerUserIdHash':
                BackupIntegrity.legacyPreP04Sha256String('google_sub_p04'),
            'sha256Checksum':
                BackupIntegrity.legacyPreP04Sha256Bytes(legacyBytes),
          },
          createdTime: DateTime.utc(2026, 1, 15),
        );

        // Seed another user's legacy backup -> must remain filtered out!
        server.seedFile(
          id: 'drv_other_user_legacy',
          name: 'quick_notes_backup_20260114_100000.qnb',
          parentId: backupsFolderId,
          bytes: legacyBytes,
          appProperties: {
            'backupId': 'bkp_other_leg',
            'providerUserIdHash':
                BackupIntegrity.legacyPreP04Sha256String('other_google_sub'),
            'sha256Checksum':
                BackupIntegrity.legacyPreP04Sha256Bytes(legacyBytes),
          },
          createdTime: DateTime.utc(2026, 1, 14),
        );

        // Seed entry claiming hashAlgorithm='sha256' with legacy user hash -> filtered out!
        server.seedFile(
          id: 'drv_mislabeled_sha256_identity',
          name: 'quick_notes_backup_20260116_100000.qnb',
          parentId: backupsFolderId,
          bytes: newQnbBytes,
          appProperties: {
            'backupId': 'bkp_bad_tag',
            'hashAlgorithm': 'sha256',
            'providerUserIdHash':
                BackupIntegrity.legacyPreP04Sha256String('google_sub_p04'),
            'sha256Checksum': expectedNist,
          },
          createdTime: DateTime.utc(2026, 1, 16),
        );

        final listed = await driveService.listBackups();
        expect(listed.map((b) => b.remoteFileId).toList(),
            equals([uploadedMeta.remoteFileId, 'drv_legacy_ok']));

        // 11c. Download & restore new upload; verify 1-bit corruption and unsupported/mismatched algorithms fail closed
        final downloadedNew = File(p.join(workDir.path, 'dl_new.qnb'));
        await driveService.downloadBackup(
          remoteFileId: uploadedMeta.remoteFileId,
          destinationLocalFile: downloadedNew,
        );
        expect(downloadedNew.readAsBytesSync(), equals(newQnbBytes));

        final db = await dbService.database;
        await db.delete('notes');
        await db.delete('folders');
        await db.delete('tasks');
        File(p.join(docsDir.path, 'att_photo.png')).deleteSync();

        final restoredNewFromCloud = await restoreEngine.restoreFromBackup(
          backupFilePath: downloadedNew.path,
          customDocumentsDir: docsDir,
        );
        expect(restoredNewFromCloud.success, isTrue);
        expect((await notesRepo.getNotes()).single.title,
            equals('SHA-256 Audit Note'));
        expect(
          File(p.join(docsDir.path, 'att_photo.png')).readAsBytesSync(),
          equals(imgBytes),
        );

        server.corruptNextDownload = true;
        await expectLater(
          driveService.downloadBackup(
            remoteFileId: uploadedMeta.remoteFileId,
            destinationLocalFile: File(p.join(workDir.path, 'dl_new_bad.qnb')),
          ),
          throwsA(isA<DriveStorageException>()
              .having((e) => e.type, 'type', DriveStorageErrorType.downloadFailed)),
        );

        // Seed upload falsely pairing hashAlgorithm='sha256' with legacy checksum -> MUST reject!
        server.seedFile(
          id: 'drv_sha256_with_legacy_chk',
          name: 'bad_alg_pair.qnb',
          parentId: backupsFolderId,
          bytes: newQnbBytes,
          appProperties: {
            'hashAlgorithm': 'sha256',
            'providerUserIdHash': expectedNist,
            'sha256Checksum': BackupIntegrity.legacyPreP04Sha256Bytes(newQnbBytes),
          },
        );
        await expectLater(
          driveService.downloadBackup(
            remoteFileId: 'drv_sha256_with_legacy_chk',
            destinationLocalFile: File(p.join(workDir.path, 'dl_bad_pair.qnb')),
          ),
          throwsA(isA<DriveStorageException>()
              .having((e) => e.type, 'type', DriveStorageErrorType.downloadFailed)),
        );

        // Seed upload declaring unsupported hashAlgorithm='md5' -> MUST reject!
        server.seedFile(
          id: 'drv_md5_alg',
          name: 'bad_alg_md5.qnb',
          parentId: backupsFolderId,
          bytes: newQnbBytes,
          appProperties: {
            'hashAlgorithm': 'md5',
            'providerUserIdHash': expectedNist,
            'sha256Checksum': expectedNist,
          },
        );
        await expectLater(
          driveService.downloadBackup(
            remoteFileId: 'drv_md5_alg',
            destinationLocalFile: File(p.join(workDir.path, 'dl_bad_md5.qnb')),
          ),
          throwsA(isA<DriveStorageException>()
              .having((e) => e.type, 'type', DriveStorageErrorType.downloadFailed)),
        );

        // 11d. Download & restore legacy cloud backup end-to-end; verify corrupted legacy fails closed
        final downloadedLegacy = File(p.join(workDir.path, 'dl_legacy.qnb'));
        await driveService.downloadBackup(
          remoteFileId: 'drv_legacy_ok',
          destinationLocalFile: downloadedLegacy,
        );
        final legacyRestore = await restoreEngine.restoreFromBackup(
          backupFilePath: downloadedLegacy.path,
          customDocumentsDir: docsDir,
        );
        expect(legacyRestore.success, isTrue);
        expect((await notesRepo.getNotes()).single.title,
            equals('Cloud Legacy Note'));

        server.corruptNextDownload = true;
        await expectLater(
          driveService.downloadBackup(
            remoteFileId: 'drv_legacy_ok',
            destinationLocalFile: File(p.join(workDir.path, 'dl_leg_bad.qnb')),
          ),
          throwsA(isA<DriveStorageException>()
              .having((e) => e.type, 'type', DriveStorageErrorType.downloadFailed)),
        );
      } finally {
        await server.stop();
      }
    });
  });
}
