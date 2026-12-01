import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/controllers/account_controller.dart';
import 'package:quick_notes/controllers/backup_restore_controller.dart';
import 'package:quick_notes/models/current_user.dart';
import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/repositories/auto_backup_settings_repository.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/repositories/user_identity_repository.dart';
import 'package:quick_notes/repositories/user_repository.dart';
import 'package:quick_notes/services/backup/auto_backup_scheduler.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_integrity.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/backup_retention_manager.dart';
import 'package:quick_notes/services/backup/backup_storage_adapter.dart';
import 'package:quick_notes/services/backup/drive_storage_exception.dart';
import 'package:quick_notes/services/backup/google_drive_backup_service.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/restore_result.dart';
import 'package:quick_notes/services/backup/zip_decoder.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/vault_service.dart';
import 'package:quick_notes/views/screens/account/account_settings_screen.dart';
import 'package:quick_notes/views/screens/backup_restore_screen.dart';

class _NoOpScheduler extends AutoBackupScheduler {
  _NoOpScheduler() : super(sessionManager: SessionManager());
  @override
  Future<void> initialize({Function? customCallbackDispatcher}) async {}
  @override
  Future<void> handleFrequencyChanged(String userId) async {}
  @override
  Future<bool> scheduleForUser(String userId) async => false;
  @override
  Future<void> cancelForUser(String userId) async {}
}

class _InMemoryStorageAdapter implements BackupStorageAdapter {
  final Map<String, List<int>> _storedZips = {};
  final List<RemoteBackupMetadata> _items = [];

  @override
  Future<void> deleteBackup(String remoteFileId) async {
    _storedZips.remove(remoteFileId);
    _items.removeWhere((b) => b.remoteFileId == remoteFileId);
  }

  @override
  Future<File> downloadBackup({
    required String remoteFileId,
    required File destinationLocalFile,
  }) async {
    final bytes = _storedZips[remoteFileId];
    if (bytes == null) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.backupNotFound,
        message: 'Not found',
      );
    }
    destinationLocalFile.parent.createSync(recursive: true);
    destinationLocalFile.writeAsBytesSync(bytes, flush: true);
    return destinationLocalFile;
  }

  @override
  Future<List<RemoteBackupMetadata>> listBackups() async => List.of(_items);

  @override
  Future<RemoteBackupMetadata> uploadBackup({
    required File localBackupFile,
    required BackupManifest manifest,
  }) async {
    final id = 'mem_${_items.length + 1}';
    final bytes = localBackupFile.readAsBytesSync();
    _storedZips[id] = bytes;
    final meta = RemoteBackupMetadata(
      remoteFileId: id,
      fileName: p.basename(localBackupFile.path),
      fileSizeBytes: bytes.length,
      createdAt: manifest.createdAt,
      backupId: manifest.backupId,
      formatVersion: manifest.formatVersion,
      databaseSchemaVersion: manifest.databaseSchemaVersion,
      appVersion: manifest.appVersion,
      noteCount: manifest.contents.notes,
      folderCount: manifest.contents.folders,
      taskCount: manifest.contents.tasks,
      attachmentCount: manifest.contents.attachments,
      providerUserIdHash: manifest.identity.providerUserIdHash,
      sha256Checksum: BackupIntegrity.sha256Bytes(bytes),
    );
    _items.add(meta);
    return meta;
  }
}

class _DriveEntry {
  final String id;
  final String name;
  final String mimeType;
  final List<String> parents;
  final DateTime? createdTime;
  final Map<String, String> appProperties;
  final List<int> bytes;

  _DriveEntry({
    required this.id,
    required this.name,
    required this.mimeType,
    required this.parents,
    this.createdTime,
    this.appProperties = const {},
    this.bytes = const [],
  });

  bool get isFolder => mimeType == 'application/vnd.google-apps.folder';
}

class _HardeningDriveServer {
  late final HttpServer _server;
  final List<_DriveEntry> entries = [];
  final List<({String method, String path, Map<String, String> query})>
      requests = [];
  bool stallHeaders = false;
  bool stallBodyMidStream = false;
  int folderCreatePostCount = 0;

  int get port => _server.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> stop() async => _server.close(force: true);

  void reset() {
    entries.clear();
    requests.clear();
    stallHeaders = false;
    stallBodyMidStream = false;
    folderCreatePostCount = 0;
  }

  Future<void> _handle(HttpRequest req) async {
    final bodyBytes = await req.fold<List<int>>([], (a, b) => a..addAll(b));
    requests.add((
      method: req.method,
      path: req.uri.path,
      query: Map<String, String>.from(req.uri.queryParameters),
    ));

    if (stallHeaders) {
      // Intentionally leave response open without writing headers/closing until forced close.
      return;
    }

    if (req.method == 'POST' && req.uri.path == '/upload/drive/v3/files') {
      final bodyStr = utf8.decode(bodyBytes, allowMalformed: true);
      final metaStart = bodyStr.indexOf('{');
      final metaEnd = bodyStr.indexOf('\r\n--', metaStart);
      final metaJsonStr = metaStart >= 0 && metaEnd > metaStart
          ? bodyStr.substring(metaStart, metaEnd).trim()
          : '{}';
      final decoded = jsonDecode(metaJsonStr) as Map<String, dynamic>;
      final id = 'uploaded_${entries.length + 1}';
      final appProps = <String, String>{};
      final rawProps = decoded['appProperties'] as Map? ?? {};
      rawProps.forEach((k, v) => appProps[k.toString()] = v.toString());
      entries.add(_DriveEntry(
        id: id,
        name: decoded['name'] as String? ?? 'backup.qnb',
        mimeType: decoded['mimeType'] as String? ?? 'application/octet-stream',
        parents: (decoded['parents'] as List? ?? const []).cast<String>(),
        createdTime: DateTime.now().toUtc(),
        appProperties: appProps,
        bytes: bodyBytes,
      ));
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'id': id, 'name': decoded['name']}));
      await req.response.close();
      return;
    }

    if (req.method == 'POST' && req.uri.path == '/drive/v3/files') {
      folderCreatePostCount++;
      final decoded = jsonDecode(utf8.decode(bodyBytes)) as Map<String, dynamic>;
      final id = 'created_${entries.length + 1}';
      entries.add(_DriveEntry(
        id: id,
        name: decoded['name'] as String,
        mimeType: decoded['mimeType'] as String,
        parents: (decoded['parents'] as List).cast<String>(),
        createdTime: DateTime.now().toUtc(),
      ));
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'id': id, 'name': decoded['name']}));
      await req.response.close();
      return;
    }

    if (req.method == 'GET' && req.uri.path == '/drive/v3/files') {
      final q = req.uri.queryParameters['q'] ?? '';
      final folderWanted =
          q.contains("mimeType = 'application/vnd.google-apps.folder'");
      final matched = entries.where((e) {
        if (folderWanted) {
          if (!e.isFolder) return false;
          final nameMatch =
              RegExp(r"name = '((?:\\.|[^'])*)'").firstMatch(q)?.group(1);
          final parentMatch =
              RegExp(r"'((?:\\.|[^'])*)' in parents").firstMatch(q)?.group(1);
          final unescapedName =
              nameMatch?.replaceAll(r"\'", "'").replaceAll(r'\\', r'\');
          final unescapedParent =
              parentMatch?.replaceAll(r"\'", "'").replaceAll(r'\\', r'\');
          if (unescapedName != null && e.name != unescapedName) return false;
          if (unescapedParent != null && !e.parents.contains(unescapedParent)) {
            return false;
          }
          return true;
        } else {
          if (e.isFolder) return false;
          final parentMatch =
              RegExp(r"'((?:\\.|[^'])*)' in parents").firstMatch(q)?.group(1);
          final unescapedParent =
              parentMatch?.replaceAll(r"\'", "'").replaceAll(r'\\', r'\');
          return unescapedParent == null || e.parents.contains(unescapedParent);
        }
      }).toList();

      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'files': matched
              .map((e) => {
                    'id': e.id,
                    'name': e.name,
                    if (e.createdTime != null)
                      'createdTime': e.createdTime!.toUtc().toIso8601String(),
                    if (e.createdTime != null)
                      'modifiedTime': e.createdTime!.toUtc().toIso8601String(),
                    'size': e.bytes.length.toString(),
                    'appProperties': e.appProperties,
                  })
              .toList(),
        }));
      await req.response.close();
      return;
    }

    if (req.method == 'GET' && req.uri.path.startsWith('/drive/v3/files/')) {
      final fileId = req.uri.path.substring('/drive/v3/files/'.length);
      final match = entries.where((e) => e.id == fileId).toList();
      if (match.isEmpty) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      final file = match.first;
      if (req.uri.queryParameters['alt'] == 'media') {
        if (stallBodyMidStream) {
          req.response.statusCode = 200;
          req.response.headers.set(HttpHeaders.contentLengthHeader, '1024');
          req.response.add([1, 2, 3, 4]);
          await req.response.flush();
          return;
        }
        req.response.statusCode = 200;
        req.response.headers
            .set(HttpHeaders.contentLengthHeader, '${file.bytes.length}');
        req.response.add(file.bytes);
        await req.response.close();
        return;
      }
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'id': file.id,
          'name': file.name,
          'size': file.bytes.length.toString(),
          'appProperties': file.appProperties,
        }));
      await req.response.close();
      return;
    }

    req.response.statusCode = 404;
    await req.response.close();
  }
}

class _HardeningNativeHttp extends HttpOverrides {}

class _HardeningLoopbackClient implements HttpClient {
  final int port;
  final HttpClient _inner = HttpOverrides.runWithHttpOverrides(
    () => HttpClient()..idleTimeout = const Duration(milliseconds: 100),
    _HardeningNativeHttp(),
  );
  _HardeningLoopbackClient(this.port);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    return _inner.openUrl(
      method,
      Uri(
        scheme: 'http',
        host: InternetAddress.loopbackIPv4.address,
        port: port,
        path: url.path,
        queryParameters: url.queryParameters.isEmpty ? null : url.queryParameters,
      ),
    );
  }

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAuthClient implements GoogleSignInAuthorizationClient {
  @override
  Future<GoogleSignInClientAuthorization?> authorizationForScopes(
    List<String> scopes,
  ) async =>
      const GoogleSignInClientAuthorization(
          accessToken: 'ya29.release_hardening');

  @override
  Future<GoogleSignInClientAuthorization> authorizeScopes(
    List<String> scopes,
  ) async =>
      const GoogleSignInClientAuthorization(
          accessToken: 'ya29.release_hardening');

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    bool promptIfNecessary = false,
  }) async =>
      {'Authorization': 'Bearer ya29.release_hardening'};

  @override
  Future<GoogleSignInServerAuthorization?> authorizeServer(
    List<String> scopes,
  ) async =>
      null;

  @override
  Future<void> clearAuthorizationToken({required String accessToken}) async {}
}

class _FakeGoogleSignIn implements GoogleSignIn {
  final _FakeAuthClient _authClient = _FakeAuthClient();

  @override
  GoogleSignInAuthorizationClient get authorizationClient => _authClient;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HookedDatabase implements Database {
  final Database _inner;
  bool throwOnStage4TasksQuery = false;
  Future<void> Function()? onBeforeStage4VerifyQuery;
  bool _inStage4 = false;

  _HookedDatabase(this._inner);

  @override
  Future<T> transaction<T>(Future<T> Function(Transaction txn) action,
      {bool? exclusive}) async {
    final res = await _inner.transaction(action, exclusive: exclusive);
    _inStage4 = true;
    return res;
  }

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) async {
    if (_inStage4 && table == 'tasks') {
      if (onBeforeStage4VerifyQuery != null) {
        final cb = onBeforeStage4VerifyQuery!;
        onBeforeStage4VerifyQuery = null;
        await cb();
      }
      if (throwOnStage4TasksQuery) {
        throw StateError('Simulated Stage 4 failure after attachment write');
      }
    }
    return _inner.query(
      table,
      distinct: distinct,
      columns: columns,
      where: where,
      whereArgs: whereArgs,
      groupBy: groupBy,
      having: having,
      orderBy: orderBy,
      limit: limit,
      offset: offset,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    return switch (invocation.memberName) {
      _ => throw UnsupportedError('Unhandled member ${invocation.memberName}'),
    };
  }
}

class _HookedDatabaseService implements DatabaseService {
  final DatabaseService _inner;
  final _HookedDatabase Function(Database realDb) _wrapperBuilder;

  _HookedDatabaseService(this._inner, this._wrapperBuilder);

  @override
  Future<Database> get database async {
    final realDb = await _inner.database;
    return _wrapperBuilder(realDb);
  }

  @override
  Future<DatabaseBackupSnapshot> getBackupSnapshot(String userId) =>
      _inner.getBackupSnapshot(userId);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unhandled DatabaseService member');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DatabaseService dbService;
  late SessionManager sessionManager;
  late SqliteFoldersRepository foldersRepo;
  late SqliteNotesRepository notesRepo;
  late SqliteTasksRepository tasksRepo;
  late SqliteUserIdentityRepository identityRepo;
  late BackupEngine backupEngine;
  late RestoreEngine restoreEngine;

  late Directory rootPathProviderDocsDir;
  late Directory testWorkDir;
  late Directory backupDir;
  late Directory docsDir;
  final secureStorageStore = <String, String>{};
  late _HardeningDriveServer driveServer;

  setUpAll(() async {
    GoogleFonts.config.allowRuntimeFetching = false;
    late final MessageHandler fontHandler;
    fontHandler = (ByteData? message) async {
      if (message == null) return null;
      final key = utf8.decode(
          message.buffer.asUint8List(message.offsetInBytes, message.lengthInBytes));
      if (key.startsWith('google_fonts/')) {
        return ByteData(16);
      }
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler('flutter/assets', null);
      try {
        return await TestDefaultBinaryMessengerBinding
            .instance.defaultBinaryMessenger
            .send('flutter/assets', message);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMessageHandler('flutter/assets', fontHandler);
      }
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler('flutter/assets', fontHandler);

    rootPathProviderDocsDir = Directory.systemTemp.createTempSync('qn_rel_root_');
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async => rootPathProviderDocsDir.path,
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
        } else if (call.method == 'deleteAll') {
          secureStorageStore.clear();
        }
        return null;
      },
    );

    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;

    driveServer = _HardeningDriveServer();
    await driveServer.start();
  });

  tearDownAll(() async {
    await driveServer.stop();
    if (rootPathProviderDocsDir.existsSync()) {
      try {
        rootPathProviderDocsDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  setUp(() async {
    driveServer.reset();
    secureStorageStore.clear();
    SharedPreferences.setMockInitialValues({});
    BackupOperationLock().resetLocalState();

    // Clean path_provider images/files between tests while preserving DB file.
    if (rootPathProviderDocsDir.existsSync()) {
      for (final entity in rootPathProviderDocsDir.listSync()) {
        final base = p.basename(entity.path);
        if (base.endsWith('.db') ||
            base.endsWith('.db-wal') ||
            base.endsWith('.db-shm')) {
          continue;
        }
        try {
          entity.deleteSync(recursive: true);
        } catch (_) {}
      }
    }

    dbService = DatabaseService.instance;
    final db = await dbService.database;
    for (final t in [
      'sync_outbox',
      'tasks',
      'notes',
      'folders',
      'user_identities',
      'user_profiles',
      'users',
    ]) {
      await db.delete(t);
    }

    sessionManager = SessionManager();
    await sessionManager.clearSession();
    foldersRepo = SqliteFoldersRepository(dbService: dbService);
    notesRepo = SqliteNotesRepository(dbService: dbService);
    tasksRepo = SqliteTasksRepository(dbService: dbService);
    identityRepo = SqliteUserIdentityRepository(dbService: dbService);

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

    testWorkDir = Directory.systemTemp.createTempSync('qn_rel_test_');
    backupDir = Directory(p.join(testWorkDir.path, 'backups'))
      ..createSync(recursive: true);
    docsDir = Directory(p.join(testWorkDir.path, 'docs'))
      ..createSync(recursive: true);
  });

  tearDown(() {
    if (testWorkDir.existsSync()) {
      try {
        testWorkDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  Future<String> setupGoogleUser({
    String sub = 'google_rel_sub_001',
  }) async {
    final userId = await identityRepo.createCanonicalUserWithIdentity(
      provider: 'google',
      providerUserId: sub,
      email: 'rel@example.com',
      displayName: 'Release User',
    );
    await sessionManager.saveSession(
      userId: userId,
      sessionType: SessionType.google,
    );
    return userId;
  }

  group('C6 — Vault-locked notes / key loss / backup & restore', () {
    test('C6-1. BackupEngine detects locked note, warns on key exclusion and encrypted inline images, and excludes raw key', () async {
      final userId = await setupGoogleUser();
      await VaultService.instance.setVaultPin('1357');
      final encryptedBody =
          await VaultService.instance.encryptText('Secret ![img](attachment://x.png)');
      final vaultKey = secureStorageStore['vault_master_key']!;

      await notesRepo.insertNote(Note(
        id: 'n_vault_1',
        userId: userId,
        title: await VaultService.instance.encryptText('Vault Title'),
        content: encryptedBody,
        tags: const [],
        attachments: const [],
        isLocked: true,
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));

      final res = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(res.success, isTrue);
      expect(res.lockedNoteCount, equals(1));
      expect(res.hasWarnings, isTrue);
      expect(res.warnings.first, contains('1 vault-locked note(s)'));
      expect(res.warnings.first, contains('Vault key is never included'));
      expect(res.warnings.first, contains('inline images'));

      final entries = ZipDecoder.decode(File(res.filePath!).readAsBytesSync());
      final allJson = entries.map((e) => utf8.decode(e.data)).join('\n');
      expect(allJson, isNot(contains(vaultKey)));
      expect(allJson, isNot(contains('Secret ![')));
    });

    test('C6-2. Restore after key loss warns explicitly without fabricating key while non-vault notes restore intact', () async {
      final userId = await setupGoogleUser();
      await VaultService.instance.setVaultPin('1357');
      final encryptedTitle =
          await VaultService.instance.encryptText('Secret Title');
      final encryptedBody =
          await VaultService.instance.encryptText('Secret Body');

      await foldersRepo.insertFolder(Folder(
        id: 'f_plain_ok',
        userId: userId,
        name: 'General',
        createdAt: DateTime.utc(2026, 7, 1),
      ));
      await tasksRepo.insertTask(TaskItem(
        id: 't_plain_ok',
        userId: userId,
        title: 'Task OK',
        dueDate: DateTime.utc(2026, 7, 2),
        priority: 'Normal',
        status: TaskStatus.waiting,
        folderId: 'f_plain_ok',
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
      ));

      await notesRepo.insertNote(Note(
        id: 'n_vault_loss',
        userId: userId,
        title: encryptedTitle,
        content: encryptedBody,
        tags: const [],
        attachments: const [],
        isLocked: true,
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));
      await notesRepo.insertNote(Note(
        id: 'n_plain_ok',
        userId: userId,
        title: 'Normal Note',
        content: 'Readable body',
        tags: const [],
        attachments: const [],
        isLocked: false,
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));

      final adapter = _InMemoryStorageAdapter();
      final controller = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: adapter,
        sessionManager: sessionManager,
        autoBackupScheduler: _NoOpScheduler(),
      );

      final meta = await controller.uploadCloudBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(meta, isNotNull);
      expect(controller.warningMessage, contains('vault-locked note'));

      // Simulate reinstall / key loss + DB wipe
      secureStorageStore.clear();
      final db = await dbService.database;
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);

      final tempDl = Directory(p.join(testWorkDir.path, 'dl'))..createSync();
      final restoreRes = await controller.downloadAndRestoreCloudBackup(
        remoteFileId: meta!.remoteFileId,
        tempDownloadDir: tempDl,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes, isNotNull);
      expect(restoreRes!.success, isTrue);
      expect(restoreRes.lockedNoteCount, equals(1));
      expect(restoreRes.unrecoverableLockedNoteCount, equals(1));
      expect(restoreRes.hasUnrecoverableLockedNotes, isTrue);
      expect(await VaultService.instance.hasMasterKey(), isFalse);

      expect(controller.warningMessage, contains('cannot be decrypted without'));
      expect(controller.infoMessage, isNot(contains('Cloud restore complete!')));
      expect(controller.infoMessage, contains('1 readable note(s)'));
      expect(controller.infoMessage, contains('1 vault-locked note(s) remain encrypted'));

      final plain = await notesRepo.getNoteById('n_plain_ok');
      expect(plain?.content, equals('Readable body'));
    });

    test('C6-3a. Same-install restore decrypts locked note while preserving encrypted inline-image warning', () async {
      final userId = await setupGoogleUser();
      await VaultService.instance.setVaultPin('1357');
      final encryptedBody = await VaultService.instance.encryptText('Keep Me');

      await notesRepo.insertNote(Note(
        id: 'n_vault_same',
        userId: userId,
        title: await VaultService.instance.encryptText('T'),
        content: encryptedBody,
        tags: const [],
        attachments: const [],
        isLocked: true,
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));

      final adapter = _InMemoryStorageAdapter();
      final controller = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: adapter,
        sessionManager: sessionManager,
        autoBackupScheduler: _NoOpScheduler(),
      );

      final localRes = await controller.createLocalBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(localRes!.success, isTrue);
      expect(localRes.lockedNoteCount, equals(1));
      expect(controller.warningMessage, contains('vault-locked note(s)'));

      final restoreRes = await controller.restoreLocalBackup(
        localFile: File(localRes.filePath!),
        customDocumentsDir: docsDir,
      );
      expect(restoreRes!.success, isTrue);
      expect(restoreRes.lockedNoteCount, equals(1));
      expect(restoreRes.unrecoverableLockedNoteCount, equals(0));
      expect(restoreRes.hasWarnings, isTrue);
      expect(controller.warningMessage, contains('Inline images embedded inside encrypted'));

      final restored = await notesRepo.getNoteById('n_vault_same');
      expect(await VaultService.instance.decryptText(restored!.content), equals('Keep Me'));
    });

    testWidgets('C6-3b. BackupRestoreScreen displays amber C6 vault warning banner cleanly', (tester) async {
      late BackupRestoreController controller;
      await tester.runAsync(() async {
        final userId = await setupGoogleUser();
        await VaultService.instance.setVaultPin('1357');
        final encryptedBody = await VaultService.instance.encryptText('Banner Secret');
        await notesRepo.insertNote(Note(
          id: 'n_vault_banner',
          userId: userId,
          title: await VaultService.instance.encryptText('T'),
          content: encryptedBody,
          tags: const [],
          attachments: const [],
          isLocked: true,
          createdAt: DateTime.utc(2026, 7, 1),
          updatedAt: DateTime.utc(2026, 7, 1),
          colorValue: 0xFFFFFFFF,
        ));
        controller = BackupRestoreController(
          backupEngine: backupEngine,
          restoreEngine: restoreEngine,
          storageAdapter: _InMemoryStorageAdapter(),
          sessionManager: sessionManager,
          autoBackupScheduler: _NoOpScheduler(),
        );
        await controller.createLocalBackup(
          customBackupDir: backupDir,
          customDocumentsDir: docsDir,
        );
      });

      await tester.pumpWidget(
        MaterialApp(home: BackupRestoreScreen(controller: controller)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(controller.warningMessage, contains('vault-locked note(s)'));
      expect(find.textContaining('vault-locked note(s)'), findsOneWidget);
    });
  });

  group('C7 — Pre-restore safety snapshot does not block valid restore', () {
    test('C7-1. Missing local attachment in active DB allows restore while manual backup still fails fast', () async {
      final userId = await setupGoogleUser();
      await notesRepo.insertNote(Note(
        id: 'n_valid_bkp',
        userId: userId,
        title: 'Valid Target',
        content: 'Healthy content',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));
      final validBkp = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(validBkp.success, isTrue);

      await notesRepo.insertNote(Note(
        id: 'n_missing_local_att',
        userId: userId,
        title: 'Dangling Local',
        content: '![missing](file:///nonexistent/cache/missing.png)',
        tags: const [],
        attachments: const [
          {'id': 'a1', 'path': 'file:///nonexistent/cache/missing.png'}
        ],
        createdAt: DateTime.utc(2026, 7, 2),
        updatedAt: DateTime.utc(2026, 7, 2),
        colorValue: 0xFFFFFFFF,
      ));

      final manualBkp = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(manualBkp.success, isFalse);

      final res = await restoreEngine.restoreFromBackup(
        backupFilePath: validBkp.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(res.success, isTrue);
      expect((await notesRepo.getNotes()).map((n) => n.id), equals(['n_valid_bkp']));
    });

    test('C7-2. Tampered backup archive still fails validation cleanly even when Gate 4 safety snapshot is automatic', () async {
      final userId = await setupGoogleUser();
      await notesRepo.insertNote(Note(
        id: 'n_stay',
        userId: userId,
        title: 'Keep Local',
        content: 'Original',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));
      final badArchive = File(p.join(testWorkDir.path, 'corrupt.qnb'))
        ..writeAsStringSync('not-a-valid-qnb');

      final res = await restoreEngine.restoreFromBackup(
        backupFilePath: badArchive.path,
        customDocumentsDir: docsDir,
      );
      expect(res.success, isFalse);
      expect(res.error?.type, equals(RestoreErrorType.validationFailed));
      expect((await notesRepo.getNotes()).first.id, equals('n_stay'));
    });
  });

  group('NEW-P1 — RestoreEngine preserved attachments when customDocumentsDir == null and != null', () {
    test('NEW-P1-1. Production restore with customDocumentsDir == null restores notes and attachments into path_provider docsDir', () async {
      final userId = await setupGoogleUser();
      final prodImages =
          Directory(p.join(rootPathProviderDocsDir.path, 'images'))
            ..createSync(recursive: true);
      final srcImg = File(p.join(prodImages.path, 'prod_pic.png'))
        ..writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 7, 7, 7]);

      await notesRepo.insertNote(Note(
        id: 'n_prod',
        userId: userId,
        title: 'Prod Note',
        content: '![pic](file://${srcImg.path})',
        tags: const [],
        attachments: [
          {'id': 'a_prod', 'path': 'file://${srcImg.path}'}
        ],
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));

      final bkp = await backupEngine.createBackup(customBackupDir: backupDir);
      expect(bkp.success, isTrue);

      srcImg.deleteSync();
      final db = await dbService.database;
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);

      final res = await restoreEngine.restoreFromBackup(
        backupFilePath: bkp.filePath!,
      );
      expect(res.success, isTrue);
      expect(File(p.join(prodImages.path, 'prod_pic.png')).existsSync(), isTrue);
      expect(
        File(p.join(prodImages.path, 'prod_pic.png')).readAsBytesSync(),
        equals([0x89, 0x50, 0x4E, 0x47, 7, 7, 7]),
      );
    });

    test('NEW-P1-2. Outer catch failure with customDocumentsDir == null still restores preserved attachments and cleans staged files', () async {
      final userId = await setupGoogleUser();
      final prodImages =
          Directory(p.join(rootPathProviderDocsDir.path, 'images'))
            ..createSync(recursive: true);

      // Prepare target backup containing replacement of existing_prod.png + brand-new staged_prod.png
      final existingImg = File(p.join(prodImages.path, 'existing_prod.png'))
        ..writeAsBytesSync([1, 2, 3, 4]);
      final newImg = File(p.join(prodImages.path, 'staged_prod.png'))
        ..writeAsBytesSync([9, 8, 7, 6]);
      await notesRepo.insertNote(Note(
        id: 'n_bkp_outer',
        userId: userId,
        title: 'New',
        content: '![a](file://${existingImg.path}) ![b](file://${newImg.path})',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));
      existingImg.writeAsBytesSync([10, 20, 30, 40]); // Backup captures new bytes [10,20,30,40]
      final bkp = await backupEngine.createBackup(customBackupDir: backupDir);
      expect(bkp.success, isTrue);

      // Restore pre-restore state on disk & DB
      existingImg.writeAsBytesSync([1, 2, 3, 4]);
      newImg.deleteSync();
      final db = await dbService.database;
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);

      final hookedDbService = _HookedDatabaseService(
        dbService,
        (realDb) => _HookedDatabase(realDb)..throwOnStage4TasksQuery = true,
      );
      final hookedRestore = RestoreEngine(
        dbService: hookedDbService,
        sessionManager: sessionManager,
        backupEngine: backupEngine,
      );

      final res = await hookedRestore.restoreFromBackup(
        backupFilePath: bkp.filePath!,
      );
      expect(res.success, isFalse);
      // Preserved pre-restore file bytes MUST be restored even when customDocumentsDir == null!
      expect(existingImg.existsSync(), isTrue);
      expect(existingImg.readAsBytesSync(), equals([1, 2, 3, 4]));
      // Newly staged file MUST be cleaned up!
      expect(File(p.join(prodImages.path, 'staged_prod.png')).existsSync(), isFalse);
      expect(
        File(p.join(rootPathProviderDocsDir.path, 'staged_prod.png')).existsSync(),
        isFalse,
      );
    });

    test('NEW-P1-3. Outer catch failure with customDocumentsDir != null restores preserved attachments and cleans staged files', () async {
      final userId = await setupGoogleUser();
      final customImages = Directory(p.join(docsDir.path, 'images'))
        ..createSync(recursive: true);

      final existingImg = File(p.join(customImages.path, 'existing_c.png'))
        ..writeAsBytesSync([11, 12, 13]);
      final newImg = File(p.join(customImages.path, 'staged_c.png'))
        ..writeAsBytesSync([21, 22, 23]);
      await notesRepo.insertNote(Note(
        id: 'n_bkp_custom',
        userId: userId,
        title: 'Custom',
        content: '![a](file://${existingImg.path}) ![b](file://${newImg.path})',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));
      existingImg.writeAsBytesSync([99, 98, 97]);
      final bkp = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(bkp.success, isTrue);

      existingImg.writeAsBytesSync([11, 12, 13]);
      newImg.deleteSync();
      final db = await dbService.database;
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);

      final hookedDbService = _HookedDatabaseService(
        dbService,
        (realDb) => _HookedDatabase(realDb)..throwOnStage4TasksQuery = true,
      );
      final hookedRestore = RestoreEngine(
        dbService: hookedDbService,
        sessionManager: sessionManager,
        backupEngine: backupEngine,
      );

      final res = await hookedRestore.restoreFromBackup(
        backupFilePath: bkp.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(res.success, isFalse);
      expect(existingImg.readAsBytesSync(), equals([11, 12, 13]));
      expect(File(p.join(customImages.path, 'staged_c.png')).existsSync(), isFalse);
    });
  });

  group('M4 — Deterministic Duplicate Drive Folder Selection', () {
    test('M4-1. Duplicate Quick Notes / Backups folders deterministically choose oldest createdTime and create 0 folders', () async {
      final userId = await setupGoogleUser();
      final hash = BackupIntegrity.sha256String('google_rel_sub_001');

      // Seed duplicate root folders in non-chronological order (newer first, older second)
      driveServer.entries.addAll([
        _DriveEntry(
          id: 'root_newer',
          name: 'Quick Notes',
          mimeType: 'application/vnd.google-apps.folder',
          parents: const ['root'],
          createdTime: DateTime.utc(2026, 5, 2, 10, 0, 0),
        ),
        _DriveEntry(
          id: 'root_older',
          name: 'Quick Notes',
          mimeType: 'application/vnd.google-apps.folder',
          parents: const ['root'],
          createdTime: DateTime.utc(2026, 5, 1, 10, 0, 0),
        ),
        _DriveEntry(
          id: 'bkp_newer',
          name: 'Backups',
          mimeType: 'application/vnd.google-apps.folder',
          parents: const ['root_older'],
          createdTime: DateTime.utc(2026, 5, 2, 12, 0, 0),
        ),
        _DriveEntry(
          id: 'bkp_older',
          name: 'Backups',
          mimeType: 'application/vnd.google-apps.folder',
          parents: const ['root_older'],
          createdTime: DateTime.utc(2026, 5, 1, 12, 0, 0),
        ),
        _DriveEntry(
          id: 'file_in_oldest',
          name: 'quick_notes_backup_20260701_000000.qnb',
          mimeType: 'application/octet-stream',
          parents: const ['bkp_older'],
          createdTime: DateTime.utc(2026, 7, 1, 0, 0, 0),
          appProperties: {
            'backupId': 'bkp_oldest_folder',
            'hashAlgorithm': 'sha256',
            'providerUserIdHash': hash,
            'sha256Checksum': 'a' * 64,
          },
          bytes: const [1, 2, 3],
        ),
      ]);

      final service = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: _HardeningLoopbackClient(driveServer.port),
        sessionManager: sessionManager,
      );

      final firstList = await service.listBackups();
      expect(firstList.map((e) => e.backupId), equals(['bkp_oldest_folder']));
      expect(driveServer.folderCreatePostCount, equals(0));

      // Reverse server array order and ensure identical deterministic folder selection!
      driveServer.entries.setAll(0, driveServer.entries.reversed.toList());
      final secondList = await service.listBackups();
      expect(secondList.map((e) => e.backupId), equals(['bkp_oldest_folder']));

      await notesRepo.insertNote(Note(
        id: 'n_m4_$userId',
        userId: userId,
        title: 'M4',
        content: 'Text',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));
      final bkp = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      final uploaded = await service.uploadBackup(
        localBackupFile: File(bkp.filePath!),
        manifest: bkp.validationResult!.manifest!,
      );
      expect(driveServer.folderCreatePostCount, equals(0));
      final uploadedEntry =
          driveServer.entries.firstWhere((e) => e.id == uploaded.remoteFileId);
      expect(uploadedEntry.parents, equals(['bkp_older']));
    });

    test('M4-2. Duplicate folders without createdTime tie-break deterministically by id ascending', () async {
      await setupGoogleUser();
      final hash = BackupIntegrity.sha256String('google_rel_sub_001');

      driveServer.entries.addAll([
        _DriveEntry(
          id: 'root_z',
          name: 'Quick Notes',
          mimeType: 'application/vnd.google-apps.folder',
          parents: const ['root'],
        ),
        _DriveEntry(
          id: 'root_a',
          name: 'Quick Notes',
          mimeType: 'application/vnd.google-apps.folder',
          parents: const ['root'],
        ),
        _DriveEntry(
          id: 'bkp_z',
          name: 'Backups',
          mimeType: 'application/vnd.google-apps.folder',
          parents: const ['root_a'],
        ),
        _DriveEntry(
          id: 'bkp_a',
          name: 'Backups',
          mimeType: 'application/vnd.google-apps.folder',
          parents: const ['root_a'],
        ),
        _DriveEntry(
          id: 'f_in_a',
          name: 'quick_notes_backup_20260701_000000.qnb',
          mimeType: 'application/octet-stream',
          parents: const ['bkp_a'],
          createdTime: DateTime.utc(2026, 7, 1),
          appProperties: {
            'backupId': 'bkp_tie_a',
            'hashAlgorithm': 'sha256',
            'providerUserIdHash': hash,
            'sha256Checksum': 'b' * 64,
          },
        ),
      ]);

      final service = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: _HardeningLoopbackClient(driveServer.port),
        sessionManager: sessionManager,
      );

      final listed = await service.listBackups();
      expect(listed.map((e) => e.backupId), equals(['bkp_tie_a']));
    });
  });

  group('M5 — Bounded Google Drive HTTP Timeouts', () {
    test('M5-1. Hung HTTP request headers fail closed with networkUnavailable after bounded attempts', () async {
      await setupGoogleUser();
      driveServer.stallHeaders = true;

      final service = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: _HardeningLoopbackClient(driveServer.port),
        sessionManager: sessionManager,
        requestTimeout: const Duration(milliseconds: 80),
        transferTimeout: const Duration(milliseconds: 120),
      );

      await expectLater(
        service.listBackups(),
        throwsA(isA<DriveStorageException>().having(
          (e) => e.type,
          'type',
          DriveStorageErrorType.networkUnavailable,
        )),
      );
      expect(driveServer.requests.length, equals(3));
    });

    test('M5-2. Stalled media download body times out within transferTimeout and preserves destination', () async {
      await setupGoogleUser();
      final bytes = utf8.encode('payload');
      final hash = BackupIntegrity.sha256Bytes(bytes);
      driveServer.entries.add(_DriveEntry(
        id: 'stall_file',
        name: 'quick_notes_backup_20260701_000000.qnb',
        mimeType: 'application/octet-stream',
        parents: const ['root'],
        appProperties: {
          'hashAlgorithm': 'sha256',
          'sha256Checksum': hash,
        },
        bytes: bytes,
      ));

      final service = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: _HardeningLoopbackClient(driveServer.port),
        sessionManager: sessionManager,
        requestTimeout: const Duration(milliseconds: 250),
        transferTimeout: const Duration(milliseconds: 100),
      );

      driveServer.stallBodyMidStream = true;
      final dest = File(p.join(testWorkDir.path, 'stalled_dl.qnb'));
      await expectLater(
        service.downloadBackup(
          remoteFileId: 'stall_file',
          destinationLocalFile: dest,
        ),
        throwsA(isA<DriveStorageException>().having(
          (e) => e.type,
          'type',
          DriveStorageErrorType.networkUnavailable,
        )),
      );
      expect(dest.existsSync(), isFalse);
    });
  });

  group('M6 — Responsive Layout Across 320dp, 360dp, 411dp & Font Scaling', () {
    testWidgets('M6-1. BackupRestoreScreen with banners & 1.4x font scaling has zero horizontal overflow', (tester) async {
      late BackupRestoreController controller;
      await tester.runAsync(() async {
        await setupGoogleUser();
        await VaultService.instance.setVaultPin('2468');
        controller = BackupRestoreController(
          backupEngine: backupEngine,
          restoreEngine: restoreEngine,
          storageAdapter: _InMemoryStorageAdapter(),
          sessionManager: sessionManager,
          autoBackupScheduler: _NoOpScheduler(),
        );
      });

      for (final width in [320.0, 360.0, 411.0]) {
        await tester.binding.setSurfaceSize(Size(width, 720));
        final errors = <FlutterErrorDetails>[];
        final prev = FlutterError.onError;
        FlutterError.onError = errors.add;
        try {
          await tester.pumpWidget(
            MaterialApp(
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(ctx)
                    .copyWith(textScaler: const TextScaler.linear(1.4)),
                child: child!,
              ),
              home: BackupRestoreScreen(controller: controller),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
        } finally {
          FlutterError.onError = prev;
        }
        expect(
          errors.where((e) => e.exceptionAsString().contains('RenderFlex overflowed')),
          isEmpty,
          reason: 'Width $width must have zero RenderFlex overflow at 1.4x scale',
        );
      }
      await tester.binding.setSurfaceSize(null);
    });

    testWidgets('M6-2. AccountSettingsScreen (Offline & Google) has zero horizontal overflow across 320dp, 360dp, 411dp at 1.4x scale', (tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));

      for (final sessionType in [SessionType.offline, SessionType.google]) {
        await sessionManager.saveSession(
          userId: 'usr_m6_${sessionType.name}',
          sessionType: sessionType,
        );
        await UserRepository().saveUser(CurrentUser(
          id: 'usr_m6_${sessionType.name}',
          email: 'very.long.email.address@example.com',
          displayName: 'Long Display Name',
          sessionType: sessionType,
          isOffline: sessionType == SessionType.offline,
          createdAt: DateTime.utc(2026, 7, 1),
        ));

        for (final width in [320.0, 360.0, 411.0]) {
          await tester.binding.setSurfaceSize(Size(width, 720));
          final errors = <FlutterErrorDetails>[];
          final prev = FlutterError.onError;
          FlutterError.onError = errors.add;
          try {
            final controller = AccountController(
              sessionManager: sessionManager,
              userRepository: UserRepository(),
            );
            await tester.pumpWidget(
              MaterialApp(
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx)
                      .copyWith(textScaler: const TextScaler.linear(1.4)),
                  child: child!,
                ),
                home: AccountSettingsScreen(controller: controller),
              ),
            );
            await tester.pumpAndSettle();
          } finally {
            FlutterError.onError = prev;
          }
          expect(
            errors.where((e) => e.exceptionAsString().contains('RenderFlex overflowed')),
            isEmpty,
            reason:
                'AccountSettingsScreen (${sessionType.name}) at ${width}dp with 1.4x scale must not overflow',
          );
        }
      }
    });
  });

  group('M7 — Google Drive Query Literal Escaping', () {
    test('M7-1. escapeDriveQueryLiteral escapes quotes, backslashes, and combined strings', () {
      expect(
        GoogleDriveBackupService.escapeDriveQueryLiteral('Quick Notes'),
        equals('Quick Notes'),
      );
      expect(
        GoogleDriveBackupService.escapeDriveQueryLiteral("O'Brien's"),
        equals(r"O\'Brien\'s"),
      );
      expect(
        GoogleDriveBackupService.escapeDriveQueryLiteral(r'dir\sub\file'),
        equals(r'dir\\sub\\file'),
      );
      expect(
        GoogleDriveBackupService.escapeDriveQueryLiteral(r"C:\O'Brien\notes'"),
        equals(r"C:\\O\'Brien\\notes\'"),
      );
    });

    test('M7-2. listBackups sends properly escaped parent folderId query when folder ID contains quote & backslash', () async {
      await setupGoogleUser();
      final hash = BackupIntegrity.sha256String('google_rel_sub_001');
      const weirdBackupsId = r"bkp_'special\id";

      driveServer.entries.addAll([
        _DriveEntry(
          id: 'root_id',
          name: 'Quick Notes',
          mimeType: 'application/vnd.google-apps.folder',
          parents: const ['root'],
          createdTime: DateTime.utc(2026, 7, 1),
        ),
        _DriveEntry(
          id: weirdBackupsId,
          name: 'Backups',
          mimeType: 'application/vnd.google-apps.folder',
          parents: const ['root_id'],
          createdTime: DateTime.utc(2026, 7, 1),
        ),
        _DriveEntry(
          id: 'file_special',
          name: 'quick_notes_backup_20260701_000000.qnb',
          mimeType: 'application/octet-stream',
          parents: const [weirdBackupsId],
          createdTime: DateTime.utc(2026, 7, 1),
          appProperties: {
            'backupId': 'bkp_escaped_ok',
            'hashAlgorithm': 'sha256',
            'providerUserIdHash': hash,
            'sha256Checksum': 'c' * 64,
          },
        ),
      ]);

      final service = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: _HardeningLoopbackClient(driveServer.port),
        sessionManager: sessionManager,
      );

      final items = await service.listBackups();
      expect(items.map((e) => e.backupId), equals(['bkp_escaped_ok']));
      final listReq = driveServer.requests.last;
      expect(
        listReq.query['q'],
        contains(r"'bkp_\'special\\id' in parents"),
      );
    });
  });

  group('M8 — Filename Collision, Outbox Clear, Stage-2 Cleanup & Cursor Rollback', () {
    test('M8-A. Same-second local backups generate distinct non-overwriting filenames compatible with retention pruning', () async {
      final userId = await setupGoogleUser();
      await notesRepo.insertNote(Note(
        id: 'n_m8a',
        userId: userId,
        title: 'Quick',
        content: 'Collision check',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));

      final r1 = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      final r2 = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      final r3 = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(r1.success && r2.success && r3.success, isTrue);
      expect({r1.filePath, r2.filePath, r3.filePath}.length, equals(3));
      expect(File(r1.filePath!).existsSync(), isTrue);
      expect(File(r2.filePath!).existsSync(), isTrue);
      expect(File(r3.filePath!).existsSync(), isTrue);
      expect(p.basename(r2.filePath!), endsWith('_2.qnb'));
      expect(p.basename(r3.filePath!), endsWith('_3.qnb'));

      expect(
        BackupRetentionManager.parseTimestampFromFilename(p.basename(r2.filePath!)),
        isNotNull,
      );

      final retention = BackupRetentionManager(
        settingsRepository: AutoBackupSettingsRepository(
          prefs: await SharedPreferences.getInstance(),
        ),
      );
      final pruned = await retention.pruneLocalBackups(
        autoBackupDir: backupDir,
        maxRetained: 2,
      );
      expect(pruned, equals(1));
      // Newest sequence (_2, _3) kept, oldest unsuffixed in same second pruned!
      expect(File(r1.filePath!).existsSync(), isFalse);
      expect(File(r2.filePath!).existsSync(), isTrue);
      expect(File(r3.filePath!).existsSync(), isTrue);
    });

    test('M8-B. Restore clears stale sync_outbox rows strictly for activeUserId while leaving other users untouched', () async {
      final userA = await setupGoogleUser(sub: 'sub_a');
      await notesRepo.insertNote(Note(
        id: 'n_out_base',
        userId: userA,
        title: 'Base',
        content: 'Base',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));
      final bkp = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );

      // Insert extra mutation for userA and an outbox item for userB
      await notesRepo.insertNote(Note(
        id: 'n_out_pending',
        userId: userA,
        title: 'Pending A',
        content: 'Should clear',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 7, 2),
        updatedAt: DateTime.utc(2026, 7, 2),
        colorValue: 0xFFFFFFFF,
      ));
      final db = await dbService.database;
      await db.insert('sync_outbox', {
        'id': 'out_other_user',
        'operationId': 'op_other_user',
        'userId': 'usr_other_b',
        'entityType': 'note',
        'entityId': 'n_b',
        'operation': 'create',
        'payload': '{}',
        'localVersion': 1,
        'createdAt': DateTime.utc(2026, 7, 2).toIso8601String(),
        'attemptCount': 0,
        'status': 'pending',
      });

      final res = await restoreEngine.restoreFromBackup(
        backupFilePath: bkp.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(res.success, isTrue);

      final aOutbox = await db
          .query('sync_outbox', where: 'userId = ?', whereArgs: [userA]);
      final bOutbox = await db
          .query('sync_outbox', where: 'userId = ?', whereArgs: ['usr_other_b']);
      expect(aOutbox, isEmpty);
      expect(bOutbox.length, equals(1));
    });

    test('M8-C. Failed DB restore removes newly staged Stage 2 attachments while keeping pre-existing user attachments', () async {
      final userId = await setupGoogleUser();
      final imagesDir = Directory(p.join(docsDir.path, 'images'))
        ..createSync(recursive: true);

      final stagedNew = File(p.join(imagesDir.path, 'new_staged_m8c.png'))
        ..writeAsBytesSync([1, 3, 5, 7]);
      await notesRepo.insertNote(Note(
        id: 'n_abort_m8c',
        userId: userId,
        title: 'Target',
        content: '![new](file://${stagedNew.path})',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));
      final bkp = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(bkp.success, isTrue);

      // Clean DB & delete new_staged_m8c, keep unrelated pre-existing user attachment
      stagedNew.deleteSync();
      final unrelatedUserFile = File(p.join(imagesDir.path, 'unrelated_keep.png'))
        ..writeAsBytesSync([9, 9, 9]);
      final db = await dbService.database;
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);

      await db.execute('''
        CREATE TRIGGER abort_m8c_insert
        BEFORE INSERT ON notes
        WHEN NEW.id = 'n_abort_m8c'
        BEGIN
          SELECT RAISE(ABORT, 'Simulated DB failure');
        END;
      ''');

      try {
        final res = await restoreEngine.restoreFromBackup(
          backupFilePath: bkp.filePath!,
          customDocumentsDir: docsDir,
        );
        expect(res.success, isFalse);
        expect(res.error?.type, equals(RestoreErrorType.databaseRestoreFailed));
      } finally {
        await db.execute('DROP TRIGGER IF EXISTS abort_m8c_insert');
      }

      expect(File(p.join(imagesDir.path, 'new_staged_m8c.png')).existsSync(), isFalse);
      expect(File(p.join(docsDir.path, 'new_staged_m8c.png')).existsSync(), isFalse);
      expect(unrelatedUserFile.existsSync(), isTrue);
      expect(unrelatedUserFile.readAsBytesSync(), equals([9, 9, 9]));
    });

    test('M8-D1. Stage 4 _rollbackRestore restores previousSyncCursor when non-null', () async {
      final userId = await setupGoogleUser();
      await notesRepo.insertNote(Note(
        id: 'n_drop_on_stage3_1',
        userId: userId,
        title: 'Drop Target',
        content: 'Body',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));
      final bkp = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );

      final db = await dbService.database;
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);
      await notesRepo.insertNote(Note(
        id: 'n_snap_original_1',
        userId: userId,
        title: 'Snapshot Stay',
        content: 'Pre-restore',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 7, 2),
        updatedAt: DateTime.utc(2026, 7, 2),
        colorValue: 0xFFFFFFFF,
      ));

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('sync_cursor_$userId', 'cursor_before_restore_123');

      await db.execute('''
        CREATE TRIGGER drop_inserted_m8d1
        AFTER INSERT ON notes
        WHEN NEW.id = 'n_drop_on_stage3_1'
        BEGIN
          DELETE FROM notes WHERE id = 'n_drop_on_stage3_1';
        END;
      ''');

      try {
        final res = await restoreEngine.restoreFromBackup(
          backupFilePath: bkp.filePath!,
          customDocumentsDir: docsDir,
        );
        expect(res.success, isFalse);
        expect(res.error?.type, equals(RestoreErrorType.verificationFailed));
      } finally {
        await db.execute('DROP TRIGGER IF EXISTS drop_inserted_m8d1');
      }

      expect(
        prefs.getString('sync_cursor_$userId'),
        equals('cursor_before_restore_123'),
      );
    });

    test('M8-D2. Stage 4 _rollbackRestore removes sync_cursor when previousSyncCursor == null', () async {
      final userId = await setupGoogleUser();
      await notesRepo.insertNote(Note(
        id: 'n_drop_on_stage3_2',
        userId: userId,
        title: 'Drop Target',
        content: 'Body',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
        colorValue: 0xFFFFFFFF,
      ));
      final bkp = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );

      final db = await dbService.database;
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);

      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('sync_cursor_$userId');

      await db.execute('''
        CREATE TRIGGER drop_inserted_m8d2
        AFTER INSERT ON notes
        WHEN NEW.id = 'n_drop_on_stage3_2'
        BEGIN
          DELETE FROM notes WHERE id = 'n_drop_on_stage3_2';
        END;
      ''');

      // Write a post-snapshot cursor right before Stage 4 verification invokes _rollbackRestore,
      // proving the `previousSyncCursor == null` branch explicitly removes it!
      final hookedDb = _HookedDatabaseService(
        dbService,
        (realDb) => _HookedDatabase(realDb)
          ..onBeforeStage4VerifyQuery = () async {
            final p = await SharedPreferences.getInstance();
            await p.setString('sync_cursor_$userId', 'unexpected_post_commit_cursor');
          },
      );
      final hookedRestore = RestoreEngine(
        dbService: hookedDb,
        sessionManager: sessionManager,
        backupEngine: backupEngine,
      );

      try {
        final res = await hookedRestore.restoreFromBackup(
          backupFilePath: bkp.filePath!,
          customDocumentsDir: docsDir,
        );
        expect(res.success, isFalse);
        expect(res.error?.type, equals(RestoreErrorType.verificationFailed));
      } finally {
        await db.execute('DROP TRIGGER IF EXISTS drop_inserted_m8d2');
      }

      expect(prefs.getString('sync_cursor_$userId'), isNull);
    });
  });
}
