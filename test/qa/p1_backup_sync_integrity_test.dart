import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/controllers/backup_restore_controller.dart';
import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/repositories/user_identity_repository.dart';
import 'package:quick_notes/services/backup/auto_backup_scheduler.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_format.dart';
import 'package:quick_notes/services/backup/backup_integrity.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_serializer.dart';
import 'package:quick_notes/services/backup/backup_validator.dart';
import 'package:quick_notes/services/backup/drive_storage_exception.dart';
import 'package:quick_notes/services/backup/google_drive_backup_service.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/zip_encoder.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';

class _StoredEntry {
  final String id;
  final String name;
  final String mimeType;
  final List<String> parents;
  final Map<String, String> appProperties;
  final List<int> bytes;
  final DateTime createdTime;

  _StoredEntry({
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

class _RecordedReq {
  final String method;
  final String path;
  final Map<String, String> queryParameters;
  final String? authHeader;

  _RecordedReq({
    required this.method,
    required this.path,
    required this.queryParameters,
    required this.authHeader,
  });
}

class _P1LoopbackDriveServer {
  late final HttpServer _server;
  final Map<String, _StoredEntry> entries = {};
  final List<_RecordedReq> requests = [];
  int _seq = 1;

  /// Scripted pages for non-folder GET /drive/v3/files listing if non-null.
  List<Map<String, dynamic>>? scriptedListResponses;
  int _scriptedListIdx = 0;

  String expectedValidToken = 'ya29.p1_valid_token';
  bool rejectAs401 = false;
  bool rejectAs403 = false;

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
    entries[id] = _StoredEntry(
      id: id,
      name: name,
      mimeType: 'application/vnd.google-apps.folder',
      parents: [parentId],
      appProperties: const {},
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
    entries[id] = _StoredEntry(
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
    requests.add(_RecordedReq(
      method: req.method,
      path: path,
      queryParameters: Map<String, String>.from(req.uri.queryParameters),
      authHeader: req.headers.value(HttpHeaders.authorizationHeader),
    ));

    if (rejectAs401 ||
        req.headers.value(HttpHeaders.authorizationHeader) !=
            'Bearer $expectedValidToken') {
      req.response
        ..statusCode = 401
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'error': {'code': 401, 'message': 'Unauthorized'}}));
      await req.response.close();
      return;
    }

    if (rejectAs403) {
      req.response
        ..statusCode = 403
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'error': {'code': 403, 'message': 'Forbidden'}}));
      await req.response.close();
      return;
    }

    if (req.method == 'POST' && path == '/upload/drive/v3/files') {
      final boundary =
          ContentType.parse(req.headers.contentType.toString()).parameters['boundary']!;
      final parsed = _parseMultipart(bodyBytes, boundary);
      final meta = jsonDecode(parsed.$1) as Map<String, dynamic>;
      final id = 'drv_${_seq++}';
      entries[id] = _StoredEntry(
        id: id,
        name: meta['name'] as String,
        mimeType: meta['mimeType'] as String? ?? 'application/octet-stream',
        parents: (meta['parents'] as List).cast<String>(),
        appProperties: Map<String, String>.from(meta['appProperties'] as Map),
        bytes: parsed.$2,
        createdTime: DateTime.now().toUtc(),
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
      entries[id] = _StoredEntry(
        id: id,
        name: meta['name'] as String,
        mimeType: meta['mimeType'] as String,
        parents: (meta['parents'] as List).cast<String>(),
        appProperties: const {},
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
      if (q.contains("mimeType = 'application/vnd.google-apps.folder'")) {
        final nameMatch = RegExp(r"name = '([^']+)'").firstMatch(q)?.group(1);
        final parentMatch = RegExp(r"'([^']+)' in parents").firstMatch(q)?.group(1);
        final folders = entries.values
            .where((e) =>
                e.isFolder &&
                (nameMatch == null || e.name == nameMatch) &&
                (parentMatch == null || e.parents.contains(parentMatch)))
            .map((e) => {'id': e.id, 'name': e.name})
            .toList();
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'files': folders}));
        await req.response.close();
        return;
      }

      if (scriptedListResponses != null &&
          _scriptedListIdx < scriptedListResponses!.length) {
        final body = scriptedListResponses![_scriptedListIdx++];
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(body));
        await req.response.close();
        return;
      }

      final parentMatch = RegExp(r"'([^']+)' in parents").firstMatch(q)?.group(1);
      final files = entries.values
          .where((e) => !e.isFolder && (parentMatch == null || e.parents.contains(parentMatch)))
          .map((e) => {
                'id': e.id,
                'name': e.name,
                'size': e.bytes.length.toString(),
                'createdTime': e.createdTime.toIso8601String(),
                'modifiedTime': e.createdTime.toIso8601String(),
                'appProperties': e.appProperties,
              })
          .toList();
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
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.binary
          ..contentLength = file.bytes.length
          ..add(file.bytes);
        await req.response.close();
        return;
      }
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'id': file.id,
          'size': file.bytes.length.toString(),
          'appProperties': file.appProperties,
        }));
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

class _P1HttpOverrides extends HttpOverrides {}

class _P1LoopbackHttpClient implements HttpClient {
  final int targetPort;
  final HttpClient _inner = HttpOverrides.runWithHttpOverrides(
    () => HttpClient()..idleTimeout = const Duration(milliseconds: 100),
    _P1HttpOverrides(),
  );
  _P1LoopbackHttpClient(this.targetPort);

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

class _FakeAuthorizationClient implements GoogleSignInAuthorizationClient {
  String? accessToken;
  String? refreshedTokenOnClear;
  bool canAccess = true;
  PlatformException? throwOnAuthorizationCheck;
  int authorizationForScopesCalls = 0;
  int authorizeScopesCalls = 0;
  int clearAuthorizationTokenCalls = 0;

  _FakeAuthorizationClient({
    this.accessToken = 'ya29.p1_valid_token',
    this.refreshedTokenOnClear,
  });

  @override
  Future<GoogleSignInClientAuthorization?> authorizationForScopes(
    List<String> scopes,
  ) async {
    authorizationForScopesCalls++;
    if (throwOnAuthorizationCheck != null) throw throwOnAuthorizationCheck!;
    if (!canAccess || accessToken == null) return null;
    return GoogleSignInClientAuthorization(accessToken: accessToken!);
  }

  @override
  Future<GoogleSignInClientAuthorization> authorizeScopes(
    List<String> scopes,
  ) async {
    authorizeScopesCalls++;
    if (!canAccess) {
      throw const GoogleSignInException(
        code: GoogleSignInExceptionCode.canceled,
        description: 'Drive authorization denied',
      );
    }
    accessToken ??= 'ya29.p1_valid_token';
    return GoogleSignInClientAuthorization(accessToken: accessToken!);
  }

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    bool promptIfNecessary = false,
  }) async {
    final authz = await authorizationForScopes(scopes) ??
        (promptIfNecessary ? await authorizeScopes(scopes) : null);
    if (authz == null) return null;
    return {'Authorization': 'Bearer ${authz.accessToken}'};
  }

  @override
  Future<GoogleSignInServerAuthorization?> authorizeServer(
    List<String> scopes,
  ) async =>
      null;

  @override
  Future<void> clearAuthorizationToken({required String accessToken}) async {
    clearAuthorizationTokenCalls++;
    if (refreshedTokenOnClear != null) {
      this.accessToken = refreshedTokenOnClear;
    }
  }
}

class _FakeGoogleSignIn implements GoogleSignIn {
  final _FakeAuthorizationClient authClient;

  _FakeGoogleSignIn({
    String? accessToken = 'ya29.p1_valid_token',
    String? refreshedTokenOnClear,
    _FakeAuthorizationClient? authClient,
  }) : authClient = authClient ??
            _FakeAuthorizationClient(
              accessToken: accessToken,
              refreshedTokenOnClear: refreshedTokenOnClear,
            );

  bool get canAccess => authClient.canAccess;
  set canAccess(bool value) => authClient.canAccess = value;

  PlatformException? get throwOnAuthorizationCheck =>
      authClient.throwOnAuthorizationCheck;
  set throwOnAuthorizationCheck(PlatformException? ex) =>
      authClient.throwOnAuthorizationCheck = ex;

  int get authorizationForScopesCalls => authClient.authorizationForScopesCalls;
  int get authorizeScopesCalls => authClient.authorizeScopesCalls;
  int get clearAuthorizationTokenCalls =>
      authClient.clearAuthorizationTokenCalls;

  @override
  GoogleSignInAuthorizationClient get authorizationClient => authClient;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> _driveFileJson({
  required String id,
  required String name,
  required DateTime createdTime,
  required String providerUserIdHash,
  String? hashAlgorithm = 'sha256',
}) {
  return {
    'id': id,
    'name': name,
    'size': '1024',
    'createdTime': createdTime.toUtc().toIso8601String(),
    'modifiedTime': createdTime.toUtc().toIso8601String(),
    'appProperties': {
      'backupId': 'bkp_$id',
      if (hashAlgorithm != null) 'hashAlgorithm': hashAlgorithm,
      'providerUserIdHash': providerUserIdHash,
      'sha256Checksum': '0' * 64,
    },
  };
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
  late _P1LoopbackDriveServer driveServer;
  late _P1LoopbackHttpClient httpClient;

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
    workDir = Directory.systemTemp.createTempSync('quicknotes_p1_');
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
    await sessionManager.clearSession();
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

    driveServer = _P1LoopbackDriveServer();
    await driveServer.start();
    httpClient = _P1LoopbackHttpClient(driveServer.port);
  });

  tearDown(() async {
    httpClient.close(force: true);
    await driveServer.stop();
    if (workDir.existsSync()) {
      workDir.deleteSync(recursive: true);
    }
  });

  Future<String> setupGoogleUser({String providerUserId = 'google_sub_p1'}) async {
    final userId = await identityRepo.createCanonicalUserWithIdentity(
      provider: 'google',
      providerUserId: providerUserId,
      email: 'p1@example.com',
      displayName: 'P1 User',
    );
    await sessionManager.saveSession(
      userId: userId,
      sessionType: SessionType.google,
      accessToken: 'ya29.p1_valid_token',
      idToken: 'eyJ.p1.id_token',
    );
    return userId;
  }

  group('P1-A — Drive listBackups() pagination + read-side folder behavior', () {
    test('A1. Read/list creates ZERO Drive folders when Quick Notes or Backups folder is absent', () async {
      await setupGoogleUser();
      final service = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: httpClient,
        sessionManager: sessionManager,
      );

      // Even repeated calls on empty Drive (and when only 'Quick Notes' exists without 'Backups') create 0 folders
      expect(await service.listBackups(), isEmpty);
      expect(
        driveServer.requests.where((r) => r.method == 'POST').length,
        equals(0),
      );

      driveServer.seedFolder(name: 'Quick Notes', parentId: 'root');
      expect(await service.listBackups(), isEmpty);
      expect(
        driveServer.requests.where((r) => r.method == 'POST').length,
        equals(0),
      );
      expect(driveServer.entries.values.any((e) => e.name == 'Backups'), isFalse);
    });

    test('A2. listBackups() consumes first page + second page using nextPageToken', () async {
      await setupGoogleUser();
      final rootId = driveServer.seedFolder(name: 'Quick Notes', parentId: 'root');
      driveServer.seedFolder(name: 'Backups', parentId: rootId);
      final userHash = BackupIntegrity.sha256String('google_sub_p1');

      driveServer.scriptedListResponses = [
        {
          'files': [
            _driveFileJson(
              id: 'p1',
              name: 'bkp_p1.qnb',
              createdTime: DateTime.utc(2026, 7, 1),
              providerUserIdHash: userHash,
            ),
          ],
          'nextPageToken': 'tok_page_2',
        },
        {
          'files': [
            _driveFileJson(
              id: 'p2',
              name: 'bkp_p2.qnb',
              createdTime: DateTime.utc(2026, 7, 2),
              providerUserIdHash: userHash,
            ),
          ],
        },
      ];

      final service = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: httpClient,
        sessionManager: sessionManager,
      );
      final listed = await service.listBackups();
      expect(listed.map((b) => b.remoteFileId).toList(), equals(['p2', 'p1']));

      final fileListReqs = driveServer.requests
          .where((r) =>
              r.method == 'GET' &&
              r.path == '/drive/v3/files' &&
              (r.queryParameters['q'] ?? '').contains('!= \'application/vnd.google-apps.folder\''))
          .toList();
      expect(fileListReqs.length, equals(2));
      expect(fileListReqs[0].queryParameters['fields'], contains('nextPageToken'));
      expect(fileListReqs[0].queryParameters.containsKey('pageToken'), isFalse);
      expect(fileListReqs[1].queryParameters['pageToken'], equals('tok_page_2'));
    });

    test('A3. listBackups() collects multiple pages, handles empty page cleanly, and stops at terminal page', () async {
      await setupGoogleUser();
      final rootId = driveServer.seedFolder(name: 'Quick Notes', parentId: 'root');
      driveServer.seedFolder(name: 'Backups', parentId: rootId);
      final stdHash = BackupIntegrity.sha256String('google_sub_p1');
      final legHash = BackupIntegrity.legacyPreP04Sha256String('google_sub_p1');

      driveServer.scriptedListResponses = [
        {
          'files': [
            _driveFileJson(
              id: 'm1',
              name: 'bkp_m1.qnb',
              createdTime: DateTime.utc(2026, 7, 1),
              providerUserIdHash: stdHash,
            ),
          ],
          'nextPageToken': 'tok_2',
        },
        {
          // Empty intermediate page with token must continue safely
          'files': <dynamic>[],
          'nextPageToken': 'tok_3',
        },
        {
          // Legacy item in middle page + standard item in terminal page
          'files': [
            _driveFileJson(
              id: 'm2_legacy',
              name: 'bkp_m2.qnb',
              createdTime: DateTime.utc(2026, 7, 2),
              providerUserIdHash: legHash,
              hashAlgorithm: null,
            ),
            _driveFileJson(
              id: 'other_user',
              name: 'bkp_other.qnb',
              createdTime: DateTime.utc(2026, 7, 4),
              providerUserIdHash: BackupIntegrity.sha256String('other_sub'),
            ),
          ],
          'nextPageToken': 'tok_4',
        },
        {
          'files': [
            _driveFileJson(
              id: 'm3',
              name: 'bkp_m3.qnb',
              createdTime: DateTime.utc(2026, 7, 3),
              providerUserIdHash: stdHash,
            ),
          ],
          // No nextPageToken (terminal page)
        },
      ];

      final service = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: httpClient,
        sessionManager: sessionManager,
      );
      final listed = await service.listBackups();
      expect(
        listed.map((b) => b.remoteFileId).toList(),
        equals(['m3', 'm2_legacy', 'm1']),
      );
    });

    test('A4. uploadBackup() still creates Quick Notes and Backups folders when absent, then listBackups() finds upload', () async {
      final userId = await setupGoogleUser();
      await foldersRepo.insertFolder(
        Folder(id: 'f_a4', userId: userId, name: 'F', createdAt: DateTime.utc(2026, 7, 1)),
      );
      await notesRepo.insertNote(
        Note(
          id: 'n_a4',
          userId: userId,
          folderId: 'f_a4',
          title: 'Upload Creates Folder',
          content: 'Body',
          tags: const [],
          attachments: const [],
          createdAt: DateTime.utc(2026, 7, 1),
          updatedAt: DateTime.utc(2026, 7, 1),
          colorValue: 0,
        ),
      );
      final bkp = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );

      final service = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: httpClient,
        sessionManager: sessionManager,
      );

      // Read first: 0 folders created
      expect(await service.listBackups(), isEmpty);
      expect(driveServer.entries, isEmpty);

      // Upload creates Quick Notes + Backups folders and uploads archive
      final uploaded = await service.uploadBackup(
        localBackupFile: File(bkp.filePath!),
        manifest: bkp.validationResult!.manifest!,
      );
      expect(
        driveServer.entries.values.where((e) => e.isFolder).map((e) => e.name).toSet(),
        equals({'Quick Notes', 'Backups'}),
      );

      final listedAfterUpload = await service.listBackups();
      expect(listedAfterUpload.single.remoteFileId, equals(uploaded.remoteFileId));
    });
  });

  group('P1-B — Empty/missing providerUserIdHash fails closed', () {
    test('B1. Valid user identity hash returns only own backups while rejecting empty, missing/null, and whitespace providerUserIdHash', () async {
      await setupGoogleUser();
      final rootId = driveServer.seedFolder(name: 'Quick Notes', parentId: 'root');
      driveServer.seedFolder(name: 'Backups', parentId: rootId);
      final validHash = BackupIntegrity.sha256String('google_sub_p1');

      driveServer.scriptedListResponses = [
        {
          'files': [
            _driveFileJson(
              id: 'valid_own',
              name: 'valid.qnb',
              createdTime: DateTime.utc(2026, 7, 1),
              providerUserIdHash: validHash,
            ),
            _driveFileJson(
              id: 'empty_hash',
              name: 'empty.qnb',
              createdTime: DateTime.utc(2026, 7, 2),
              providerUserIdHash: '',
            ),
            _driveFileJson(
              id: 'whitespace_hash',
              name: 'ws.qnb',
              createdTime: DateTime.utc(2026, 7, 3),
              providerUserIdHash: '   ',
            ),
            {
              'id': 'missing_key',
              'name': 'missing.qnb',
              'size': '1024',
              'createdTime': DateTime.utc(2026, 7, 4).toIso8601String(),
              'modifiedTime': DateTime.utc(2026, 7, 4).toIso8601String(),
              'appProperties': {'hashAlgorithm': 'sha256', 'sha256Checksum': '0' * 64},
            },
            {
              'id': 'null_app_props',
              'name': 'nullprops.qnb',
              'size': '1024',
              'createdTime': DateTime.utc(2026, 7, 5).toIso8601String(),
              'modifiedTime': DateTime.utc(2026, 7, 5).toIso8601String(),
              'appProperties': null,
            },
          ],
        },
      ];

      final service = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: httpClient,
        sessionManager: sessionManager,
      );
      final listed = await service.listBackups();
      expect(listed.map((b) => b.remoteFileId).toList(), equals(['valid_own']));
    });

    test('B2. Missing, empty, or whitespace active session fails closed BEFORE issuing any Drive query; empty upload hash rejected', () async {
      final service = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: httpClient,
        sessionManager: sessionManager,
      );

      // No session -> rejected with 0 Drive HTTP requests
      await expectLater(
        service.listBackups(),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.unauthenticated)),
      );
      expect(driveServer.requests, isEmpty);

      // Whitespace / empty session -> rejected with 0 Drive HTTP requests
      for (final badUserId in ['', '   ']) {
        await sessionManager.saveSession(
          userId: badUserId,
          sessionType: SessionType.offline,
        );
        await expectLater(
          service.listBackups(),
          throwsA(isA<DriveStorageException>()
              .having((e) => e.type, 'type', DriveStorageErrorType.unauthenticated)),
        );
        expect(driveServer.requests, isEmpty);
      }

      // Upload with empty providerUserIdHash -> rejected with 0 Drive HTTP requests
      final dummyQnb = File(p.join(workDir.path, 'empty_hash.qnb'))
        ..writeAsBytesSync([1, 2, 3]);
      final emptyIdManifest = BackupManifest(
        backupId: 'bkp_empty_id',
        createdAt: DateTime.utc(2026, 7, 1),
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: ''),
        contents: BackupContentCounts(folders: 0, notes: 0, tasks: 0, attachments: 0),
        checksums: {'manifest': '0' * 64},
      );
      await expectLater(
        service.uploadBackup(localBackupFile: dummyQnb, manifest: emptyIdManifest),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.uploadFailed)),
      );
      expect(driveServer.requests, isEmpty);
    });
  });

  group('P1-C — Authentication scope & 401 cache refresh handling', () {
    test('C1. authorizationForScopes normal success proceeds cleanly with valid drive.file scope', () async {
      await setupGoogleUser();
      final google = _FakeGoogleSignIn()..canAccess = true;
      final service = GoogleDriveBackupService(
        googleSignIn: google,
        httpClient: httpClient,
        sessionManager: sessionManager,
      );

      final res = await service.listBackups();
      expect(res, isEmpty);
      expect(google.authorizationForScopesCalls, equals(1));
      expect(google.authorizeScopesCalls, equals(0));
    });

    test('C2. authorizationForScopes PlatformException fails closed BEFORE network & distinguishes auth/network/permission', () async {
      await setupGoogleUser();

      // Unknown status_check_failed -> unauthenticated, 0 HTTP calls
      final googleAuthErr = _FakeGoogleSignIn()
        ..throwOnAuthorizationCheck = PlatformException(code: 'status_check_failed');
      final svcAuth = GoogleDriveBackupService(
        googleSignIn: googleAuthErr,
        httpClient: httpClient,
        sessionManager: sessionManager,
      );
      await expectLater(
        svcAuth.listBackups(),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.unauthenticated)),
      );
      expect(driveServer.requests, isEmpty);

      // Network PlatformException -> networkUnavailable, 0 HTTP calls
      final googleNetErr = _FakeGoogleSignIn()
        ..throwOnAuthorizationCheck = PlatformException(code: 'network_error', message: '7: NETWORK_ERROR');
      final svcNet = GoogleDriveBackupService(
        googleSignIn: googleNetErr,
        httpClient: httpClient,
        sessionManager: sessionManager,
      );
      await expectLater(
        svcNet.listBackups(),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.networkUnavailable)),
      );
      expect(driveServer.requests, isEmpty);

      // Access denied PlatformException -> permissionDenied, 0 HTTP calls
      final googlePermErr = _FakeGoogleSignIn()
        ..throwOnAuthorizationCheck = PlatformException(code: 'access_denied');
      final svcPerm = GoogleDriveBackupService(
        googleSignIn: googlePermErr,
        httpClient: httpClient,
        sessionManager: sessionManager,
      );
      await expectLater(
        svcPerm.listBackups(),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.permissionDenied)),
      );
      expect(driveServer.requests, isEmpty);
    });

    test('C3. HTTP 401 clears stale auth token, refreshes via authorizationForScopes, and recovers on single retry', () async {
      await setupGoogleUser();
      final rootId = driveServer.seedFolder(name: 'Quick Notes', parentId: 'root');
      driveServer.seedFolder(name: 'Backups', parentId: rootId);
      driveServer.expectedValidToken = 'ya29.fresh_recovered_token';

      final google = _FakeGoogleSignIn(
        accessToken: 'ya29.stale_expired_token',
        refreshedTokenOnClear: 'ya29.fresh_recovered_token',
      );

      final service = GoogleDriveBackupService(
        googleSignIn: google,
        httpClient: httpClient,
        sessionManager: sessionManager,
      );

      final res = await service.listBackups();
      expect(res, isEmpty);
      expect(google.clearAuthorizationTokenCalls, equals(1));
      expect(google.authorizationForScopesCalls, greaterThanOrEqualTo(2));
      // Attempt 1 failed 401 with stale token, Attempt 2 succeeded 200 for Quick Notes then 200 for Backups
      expect(driveServer.requests.first.authHeader, equals('Bearer ya29.stale_expired_token'));
      expect(driveServer.requests[1].authHeader, equals('Bearer ya29.fresh_recovered_token'));
    });

    test('C4. Repeated HTTP 401 performs bounded single token clear & refresh then fails unauthenticated', () async {
      await setupGoogleUser();
      driveServer.rejectAs401 = true;
      final google = _FakeGoogleSignIn();
      final service = GoogleDriveBackupService(
        googleSignIn: google,
        httpClient: httpClient,
        sessionManager: sessionManager,
      );

      await expectLater(
        service.listBackups(),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.unauthenticated)),
      );
      expect(google.clearAuthorizationTokenCalls, equals(1));
      expect(driveServer.requests.length, equals(2));
    });

    test('C5. HTTP 403 remains immediate permissionDenied and never becomes an auth retry loop', () async {
      await setupGoogleUser();
      driveServer.rejectAs403 = true;
      final google = _FakeGoogleSignIn();
      final service = GoogleDriveBackupService(
        googleSignIn: google,
        httpClient: httpClient,
        sessionManager: sessionManager,
        promptUserForScope: true,
      );

      await expectLater(
        service.listBackups(),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.permissionDenied)),
      );
      expect(google.clearAuthorizationTokenCalls, equals(0));
      expect(google.authorizeScopesCalls, equals(0));
      expect(driveServer.requests.length, equals(1));
    });
  });

  group('P1-D — BackupRestoreController.fetchCurrentDataCounts() schema & user isolation', () {
    BackupRestoreController buildController() {
      final service = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: httpClient,
        sessionManager: sessionManager,
      );
      return BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: service,
        sessionManager: sessionManager,
        autoBackupScheduler: _NoOpAutoBackupScheduler(),
      );
    }

    test('D1. Returns exact zero, one, and multiple mixed counts while excluding trashed records', () async {
      final userId = await setupGoogleUser();
      final controller = buildController();

      // Zero records
      expect(
        await controller.fetchCurrentDataCounts(),
        equals({'notes': 0, 'folders': 0, 'tasks': 0, 'attachments': 0}),
      );

      final now = DateTime.utc(2026, 7, 1);
      // 1 record of each
      await foldersRepo.insertFolder(
        Folder(id: 'f_d1', userId: userId, name: 'Folder 1', createdAt: now, updatedAt: now),
      );
      await notesRepo.insertNote(
        Note(
          id: 'n_d1',
          userId: userId,
          folderId: 'f_d1',
          title: 'Note 1',
          content: 'A',
          tags: const [],
          attachments: const [],
          createdAt: now,
          updatedAt: now,
          colorValue: 0,
        ),
      );
      await tasksRepo.insertTask(
        TaskItem(
          id: 't_d1',
          userId: userId,
          folderId: 'f_d1',
          title: 'Task 1',
          dueDate: now,
          priority: 'Low',
          status: TaskStatus.waiting,
          createdAt: now,
          updatedAt: now,
        ),
      );
      expect(
        await controller.fetchCurrentDataCounts(),
        equals({'notes': 1, 'folders': 1, 'tasks': 1, 'attachments': 0}),
      );

      // Multiple mixed + trashed items excluded
      await foldersRepo.insertFolder(
        Folder(id: 'f_d2', userId: userId, name: 'Folder 2', createdAt: now, updatedAt: now),
      );
      await foldersRepo.insertFolder(
        Folder(
          id: 'f_trashed',
          userId: userId,
          name: 'Trashed Folder',
          createdAt: now,
          updatedAt: now,
          isDeleted: true,
        ),
      );
      await notesRepo.insertNote(
        Note(
          id: 'n_d2',
          userId: userId,
          folderId: 'f_d1',
          title: 'Note 2',
          content: 'B',
          tags: const [],
          attachments: const [],
          createdAt: now,
          updatedAt: now,
          colorValue: 0,
        ),
      );
      await notesRepo.insertNote(
        Note(
          id: 'n_d3',
          userId: userId,
          folderId: 'f_d2',
          title: 'Note 3',
          content: 'C',
          tags: const [],
          attachments: const [],
          createdAt: now,
          updatedAt: now,
          colorValue: 0,
        ),
      );
      await notesRepo.insertNote(
        Note(
          id: 'n_trashed',
          userId: userId,
          folderId: 'f_d1',
          title: 'Trashed Note',
          content: 'T',
          tags: const [],
          attachments: const [],
          createdAt: now,
          updatedAt: now,
          colorValue: 0,
          isDeleted: true,
        ),
      );
      await tasksRepo.insertTask(
        TaskItem(
          id: 't_d2',
          userId: userId,
          folderId: 'f_d2',
          title: 'Task 2',
          dueDate: now,
          priority: 'High',
          status: TaskStatus.waiting,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final db = await dbService.database;
      await db.insert('tasks', {
        ...TaskItem(
          id: 't_trashed',
          userId: userId,
          folderId: 'f_d1',
          title: 'Trashed Task',
          dueDate: now,
          priority: 'None',
          status: TaskStatus.waiting,
          createdAt: now,
          updatedAt: now,
        ).toMap(),
        'isDeleted': 1,
      });

      expect(
        await controller.fetchCurrentDataCounts(),
        equals({'notes': 3, 'folders': 2, 'tasks': 2, 'attachments': 0}),
      );
    });

    test('D2. Enforces active-user isolation & zero counts when signed out', () async {
      final userA = await setupGoogleUser(providerUserId: 'google_sub_user_a');
      final now = DateTime.utc(2026, 7, 1);
      await foldersRepo.insertFolder(
        Folder(id: 'fa_1', userId: userA, name: 'A Folder', createdAt: now, updatedAt: now),
      );
      await notesRepo.insertNote(
        Note(
          id: 'na_1',
          userId: userA,
          folderId: 'fa_1',
          title: 'A Note 1',
          content: 'A1',
          tags: const [],
          attachments: const [],
          createdAt: now,
          updatedAt: now,
          colorValue: 0,
        ),
      );
      await notesRepo.insertNote(
        Note(
          id: 'na_2',
          userId: userA,
          folderId: 'fa_1',
          title: 'A Note 2',
          content: 'A2',
          tags: const [],
          attachments: const [],
          createdAt: now,
          updatedAt: now,
          colorValue: 0,
        ),
      );

      final userB = await identityRepo.createCanonicalUserWithIdentity(
        provider: 'google',
        providerUserId: 'google_sub_user_b',
        email: 'b@example.com',
        displayName: 'User B',
      );
      await sessionManager.saveSession(userId: userB, sessionType: SessionType.google);
      await tasksRepo.insertTask(
        TaskItem(
          id: 'tb_1',
          userId: userB,
          title: 'B Task',
          dueDate: now,
          priority: 'Medium',
          status: TaskStatus.waiting,
          createdAt: now,
          updatedAt: now,
        ),
      );

      final controller = buildController();
      expect(
        await controller.fetchCurrentDataCounts(),
        equals({'notes': 0, 'folders': 0, 'tasks': 1, 'attachments': 0}),
      );

      await sessionManager.saveSession(userId: userA, sessionType: SessionType.google);
      expect(
        await controller.fetchCurrentDataCounts(),
        equals({'notes': 2, 'folders': 1, 'tasks': 0, 'attachments': 0}),
      );

      await sessionManager.clearSession();
      expect(
        await controller.fetchCurrentDataCounts(),
        equals({'notes': 0, 'folders': 0, 'tasks': 0, 'attachments': 0}),
      );
    });
  });

  group('P1-E — Back Up to Drive captures fresh live snapshot', () {
    test('E1. Create backup -> edit/add note + attachment -> Back Up to Drive -> downloaded Drive backup has fresh data', () async {
      final userId = await setupGoogleUser();
      final now = DateTime.utc(2026, 7, 1);
      await foldersRepo.insertFolder(
        Folder(id: 'f_e1', userId: userId, name: 'Folder E1', createdAt: now, updatedAt: now),
      );
      await notesRepo.insertNote(
        Note(
          id: 'n_e1_v1',
          userId: userId,
          folderId: 'f_e1',
          title: 'Initial Note V1',
          content: 'Old body',
          tags: const [],
          attachments: const [],
          createdAt: now,
          updatedAt: now,
          colorValue: 0,
        ),
      );

      final driveService = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: httpClient,
        sessionManager: sessionManager,
      );
      final controller = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: driveService,
        sessionManager: sessionManager,
        autoBackupScheduler: _NoOpAutoBackupScheduler(),
      );

      // Step 1: Create earlier local backup (will become stale)
      final localBkp = await controller.createLocalBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(localBkp?.success, isTrue);

      // Step 2: Modify existing note, add a new note + image attachment, add task WITHOUT calling createLocalBackup()
      final imgBytes = [10, 20, 30, 40, 50];
      final imgPath = p.join(docsDir.path, 'fresh_img.png');
      File(imgPath).writeAsBytesSync(imgBytes);
      await notesRepo.updateNote(
        Note(
          id: 'n_e1_v1',
          userId: userId,
          folderId: 'f_e1',
          title: 'Updated Note V2',
          content: 'Freshly edited body',
          tags: const ['updated'],
          attachments: const [],
          createdAt: now,
          updatedAt: now.add(const Duration(minutes: 5)),
          colorValue: 0,
        ),
      );
      await notesRepo.insertNote(
        Note(
          id: 'n_e1_v2',
          userId: userId,
          folderId: 'f_e1',
          title: 'Brand New Cloud Note',
          content: 'With attachment ![img](attachment://fresh_img.png)',
          tags: const ['fresh'],
          attachments: [
            {'id': 'att_fresh', 'path': imgPath, 'type': 'image'}
          ],
          createdAt: now.add(const Duration(minutes: 6)),
          updatedAt: now.add(const Duration(minutes: 6)),
          colorValue: 0,
        ),
      );
      await tasksRepo.insertTask(
        TaskItem(
          id: 't_e1_fresh',
          userId: userId,
          folderId: 'f_e1',
          title: 'Fresh Task After Local Backup',
          dueDate: now.add(const Duration(days: 1)),
          priority: 'High',
          status: TaskStatus.waiting,
          createdAt: now,
          updatedAt: now,
        ),
      );

      // Step 3: Call uploadCloudBackup directly (no args, simulating UI "Back Up to Drive")
      final uploaded = await controller.uploadCloudBackup();
      expect(uploaded, isNotNull);
      expect(uploaded!.noteCount, equals(2));
      expect(uploaded.taskCount, equals(1));
      expect(uploaded.attachmentCount, equals(1));
      expect(uploaded.backupId, isNot(equals(localBkp!.validationResult!.manifest!.backupId)));

      // Step 4: Download from Drive and verify fresh content & attachment bytes
      final dlFile = File(p.join(workDir.path, 'e1_dl.qnb'));
      await driveService.downloadBackup(
        remoteFileId: uploaded.remoteFileId,
        destinationLocalFile: dlFile,
      );
      final dlArchive = BackupArchiveInput.fromZipBytes(dlFile.readAsBytesSync());
      final notesStr = dlArchive.getFileString(BackupFormat.notesDataFileName)!;
      expect(notesStr, contains('Updated Note V2'));
      expect(notesStr, contains('Brand New Cloud Note'));
      expect(dlArchive.entries['attachments/fresh_img.png'], equals(imgBytes));
    });

    test('E2. Do NOT create local backup -> change/add data -> Back Up to Drive -> Drive backup contains changed data', () async {
      final userId = await setupGoogleUser();
      final now = DateTime.utc(2026, 7, 1);

      final driveService = GoogleDriveBackupService(
        googleSignIn: _FakeGoogleSignIn(),
        httpClient: httpClient,
        sessionManager: sessionManager,
      );
      final controller = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: driveService,
        sessionManager: sessionManager,
        autoBackupScheduler: _NoOpAutoBackupScheduler(),
      );

      // Never call createLocalBackup(); seed fresh DB state + attachment directly
      await foldersRepo.insertFolder(
        Folder(id: 'f_e2', userId: userId, name: 'NoLocalFolder', createdAt: now, updatedAt: now),
      );
      final imgBytes = [1, 3, 5, 7, 9];
      final imgPath = p.join(docsDir.path, 'nolocal_img.png');
      File(imgPath).writeAsBytesSync(imgBytes);
      await notesRepo.insertNote(
        Note(
          id: 'n_e2',
          userId: userId,
          folderId: 'f_e2',
          title: 'Direct To Drive Note',
          content: 'Pic ![p](attachment://nolocal_img.png)',
          tags: const [],
          attachments: [
            {'id': 'a_e2', 'path': imgPath, 'type': 'image'}
          ],
          createdAt: now,
          updatedAt: now,
          colorValue: 0,
        ),
      );

      final uploaded = await controller.uploadCloudBackup(
        customDocumentsDir: docsDir,
      );
      expect(uploaded, isNotNull);
      expect(uploaded!.noteCount, equals(1));
      expect(uploaded.folderCount, equals(1));
      expect(uploaded.attachmentCount, equals(1));

      final dlFile = File(p.join(workDir.path, 'e2_dl.qnb'));
      await driveService.downloadBackup(
        remoteFileId: uploaded.remoteFileId,
        destinationLocalFile: dlFile,
      );
      final db = await dbService.database;
      await db.delete('notes');
      await db.delete('folders');
      File(imgPath).deleteSync();

      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: dlFile.path,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue);
      expect((await notesRepo.getNotes()).single.title, equals('Direct To Drive Note'));
      expect(File(imgPath).readAsBytesSync(), equals(imgBytes));
    });
  });

  group('P1-F — BackupFormat.defaultAppVersion alignment & historical compatibility', () {
    test('F1. Newly generated backup manifest records appVersion=1.1.8+10 and preserves formatVersion=1', () async {
      final userId = await setupGoogleUser();
      final now = DateTime.utc(2026, 7, 1);
      await notesRepo.insertNote(
        Note(
          id: 'n_f1',
          userId: userId,
          title: 'Version Check Note',
          content: 'Check appVersion',
          tags: const [],
          attachments: const [],
          createdAt: now,
          updatedAt: now,
          colorValue: 0,
        ),
      );

      final res = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(res.success, isTrue);

      final manifest = res.validationResult!.manifest!;
      expect(manifest.appVersion, equals('1.1.8+10'));
      expect(manifest.formatVersion, equals(1));
      expect(BackupFormat.defaultAppVersion, equals('1.1.8+10'));
    });

    test('F2. Existing historical backup created with older appVersion=1.1.0+2 validates & restores cleanly', () async {
      final userId = await setupGoogleUser();
      final now = DateTime.utc(2026, 5, 1);
      final oldFoldersBytes = utf8.encode(BackupSerializer.serializeFolders([
        Folder(id: 'f_oldver', userId: userId, name: 'Old App Ver Folder', createdAt: now, updatedAt: now),
      ]));
      final oldNotesBytes = utf8.encode(BackupSerializer.serializeNotes([
        Note(
          id: 'n_oldver',
          userId: userId,
          folderId: 'f_oldver',
          title: 'Created in 1.1.0+2',
          content: 'Historical backup',
          tags: const [],
          attachments: const [],
          createdAt: now,
          updatedAt: now,
          colorValue: 0,
        ),
      ]));
      final oldTasksBytes = utf8.encode(BackupSerializer.serializeTasks(const []));

      final checksums = <String, String>{
        BackupFormat.foldersDataFileName: BackupIntegrity.sha256Bytes(oldFoldersBytes),
        BackupFormat.notesDataFileName: BackupIntegrity.sha256Bytes(oldNotesBytes),
        BackupFormat.tasksDataFileName: BackupIntegrity.sha256Bytes(oldTasksBytes),
      };
      final unsignedManifest = BackupManifest(
        formatVersion: BackupFormat.formatVersion,
        backupId: 'bkp_oldver_1102',
        createdAt: now,
        appVersion: '1.1.0+2',
        databaseSchemaVersion: BackupFormat.databaseSchemaVersion,
        identity: BackupManifestIdentity(
          provider: 'google',
          providerUserIdHash: BackupIntegrity.sha256String('google_sub_p1'),
        ),
        contents: BackupContentCounts(folders: 1, notes: 1, tasks: 0, attachments: 0),
        checksums: checksums,
      );
      checksums['manifest'] = unsignedManifest.computeManifestChecksum();
      final signedManifest = BackupManifest(
        formatVersion: BackupFormat.formatVersion,
        backupId: unsignedManifest.backupId,
        createdAt: unsignedManifest.createdAt,
        appVersion: '1.1.0+2',
        databaseSchemaVersion: BackupFormat.databaseSchemaVersion,
        identity: unsignedManifest.identity,
        contents: unsignedManifest.contents,
        checksums: checksums,
      );

      final zipBytes = ZipEncoder.encode([
        ZipInputEntry(name: BackupFormat.manifestFileName, bytes: utf8.encode(signedManifest.toJsonString())),
        ZipInputEntry(name: BackupFormat.foldersDataFileName, bytes: oldFoldersBytes),
        ZipInputEntry(name: BackupFormat.notesDataFileName, bytes: oldNotesBytes),
        ZipInputEntry(name: BackupFormat.tasksDataFileName, bytes: oldTasksBytes),
      ]);
      final oldFile = File(p.join(backupDir.path, 'hist_1102.qnb'))..writeAsBytesSync(zipBytes);

      final restoreEngine = RestoreEngine(
        dbService: dbService,
        sessionManager: sessionManager,
        backupEngine: backupEngine,
      );
      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: oldFile.path,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue);
      expect((await notesRepo.getNotes()).single.title, equals('Created in 1.1.0+2'));
    });
  });
}

class _NoOpAutoBackupScheduler extends AutoBackupScheduler {
  _NoOpAutoBackupScheduler() : super(sessionManager: SessionManager());
  @override
  Future<void> initialize({Function? customCallbackDispatcher}) async {}
  @override
  Future<void> handleFrequencyChanged(String userId) async {}
  @override
  Future<bool> scheduleForUser(String userId) async => false;
  @override
  Future<void> cancelForUser(String userId) async {}
}
