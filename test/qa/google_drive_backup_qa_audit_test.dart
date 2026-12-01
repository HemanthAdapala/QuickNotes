import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/controllers/backup_restore_controller.dart';
import 'package:quick_notes/models/auto_backup_config.dart';
import 'package:quick_notes/models/auto_backup_frequency.dart';
import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/recurrence_rule.dart';
import 'package:quick_notes/models/reminder_mode.dart';
import 'package:quick_notes/models/repeat_rule.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/repositories/auto_backup_settings_repository.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/repositories/user_identity_repository.dart';
import 'package:quick_notes/services/authentication_service.dart';
import 'package:quick_notes/services/backup/auto_backup_coordinator.dart';
import 'package:quick_notes/services/backup/auto_backup_scheduler.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_format.dart';
import 'package:quick_notes/services/backup/backup_integrity.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/backup_retention_manager.dart';
import 'package:quick_notes/services/backup/backup_serializer.dart';
import 'package:quick_notes/services/backup/backup_validator.dart';
import 'package:quick_notes/services/backup/drive_storage_exception.dart';
import 'package:quick_notes/services/backup/google_drive_backup_service.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/restore_result.dart';
import 'package:quick_notes/services/backup/zip_decoder.dart';
import 'package:quick_notes/services/backup/zip_encoder.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/vault_service.dart';

// ── Test Infrastructure: Loopback Google Drive REST v3 Simulator ─────────────

class _RecordedDriveRequest {
  final String method;
  final String path;
  final Map<String, String> queryParameters;
  final String? authorization;
  final String? contentType;
  final List<int> bodyBytes;

  _RecordedDriveRequest({
    required this.method,
    required this.path,
    required this.queryParameters,
    required this.authorization,
    required this.contentType,
    required this.bodyBytes,
  });
}

class _StoredDriveEntry {
  final String id;
  final String name;
  final String mimeType;
  final List<String> parents;
  final Map<String, String> appProperties;
  final List<int> bytes;
  final DateTime createdTime;
  final DateTime modifiedTime;
  bool trashed;

  _StoredDriveEntry({
    required this.id,
    required this.name,
    required this.mimeType,
    required this.parents,
    required this.appProperties,
    required this.bytes,
    required this.createdTime,
    required this.modifiedTime,
  }) : trashed = false;

  bool get isFolder => mimeType == 'application/vnd.google-apps.folder';
}

/// Real loopback HTTP server emulating Google Drive REST v3 endpoints used by
/// [GoogleDriveBackupService]. Used strictly for local automated integration tests
/// (NOT a live Google Cloud Drive backend).
class LoopbackGoogleDriveServer {
  late final HttpServer _server;
  // ignore: library_private_types_in_public_api
  final List<_RecordedDriveRequest> requests = [];
  // ignore: library_private_types_in_public_api
  final Map<String, _StoredDriveEntry> entries = {};
  int _nextId = 1;

  String expectedValidToken = 'ya29.valid_qa_token';
  bool rejectTokensAs401 = false;
  bool rejectAsInsufficientScope403 = false;
  bool returnEmptyIdOnUpload = false;
  bool failMetadataGetWith500 = false;
  bool failMetadataGetWith404 = false;
  bool corruptNextMediaDownload = false;
  int? listPageSize;
  final List<int> queuedHttpErrorCodes = [];

  int get port => _server.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handleRequest);
  }

  Future<void> stop() async {
    await _server.close(force: true);
  }

  void reset() {
    requests.clear();
    entries.clear();
    _nextId = 1;
    expectedValidToken = 'ya29.valid_qa_token';
    rejectTokensAs401 = false;
    rejectAsInsufficientScope403 = false;
    returnEmptyIdOnUpload = false;
    failMetadataGetWith500 = false;
    failMetadataGetWith404 = false;
    corruptNextMediaDownload = false;
    listPageSize = null;
    queuedHttpErrorCodes.clear();
  }

  void seedRawFile({
    required String id,
    required String name,
    required String parentId,
    required List<int> bytes,
    required Map<String, String> appProperties,
    DateTime? createdTime,
  }) {
    final ts = createdTime ?? DateTime.now().toUtc();
    entries[id] = _StoredDriveEntry(
      id: id,
      name: name,
      mimeType: 'application/octet-stream',
      parents: [parentId],
      appProperties: appProperties,
      bytes: bytes,
      createdTime: ts,
      modifiedTime: ts,
    );
  }

  Future<void> _handleRequest(HttpRequest req) async {
    final body = await req.fold<List<int>>([], (acc, chunk) => acc..addAll(chunk));
    final auth = req.headers.value(HttpHeaders.authorizationHeader);
    final ct = req.headers.value(HttpHeaders.contentTypeHeader);

    requests.add(_RecordedDriveRequest(
      method: req.method,
      path: req.uri.path,
      queryParameters: Map<String, String>.from(req.uri.queryParameters),
      authorization: auth,
      contentType: ct,
      bodyBytes: body,
    ));

    if (queuedHttpErrorCodes.isNotEmpty) {
      final code = queuedHttpErrorCodes.removeAt(0);
      req.response.statusCode = code;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'error': {'code': code, 'message': 'Queued fault $code'}}));
      await req.response.close();
      return;
    }

    if (rejectTokensAs401 || auth != 'Bearer $expectedValidToken') {
      req.response.statusCode = 401;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'error': {'code': 401, 'message': 'Invalid Credentials'}}));
      await req.response.close();
      return;
    }

    if (rejectAsInsufficientScope403) {
      req.response.statusCode = 403;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'error': {
          'code': 403,
          'message': 'Insufficient Permission: Request had insufficient authentication scopes.',
        }
      }));
      await req.response.close();
      return;
    }

    final path = req.uri.path;

    // 1. Multipart upload: POST /upload/drive/v3/files?uploadType=multipart
    if (req.method == 'POST' && path == '/upload/drive/v3/files') {
      if (returnEmptyIdOnUpload) {
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({}));
        await req.response.close();
        return;
      }

      final boundaryMatch = RegExp(r'boundary=([^\s;]+)').firstMatch(ct ?? '');
      if (boundaryMatch == null) {
        req.response.statusCode = 400;
        await req.response.close();
        return;
      }
      final boundary = boundaryMatch.group(1)!;
      final parsed = _parseMultipartRelated(body, boundary);
      final metaJson = jsonDecode(utf8.decode(parsed.$1)) as Map<String, dynamic>;
      final binaryPayload = parsed.$2;

      final id = 'drv_file_${_nextId++}';
      final now = DateTime.now().toUtc();
      final appProps = <String, String>{};
      final rawProps = metaJson['appProperties'] as Map? ?? {};
      rawProps.forEach((k, v) {
        appProps[k.toString()] = v.toString();
      });

      final entry = _StoredDriveEntry(
        id: id,
        name: metaJson['name'] as String,
        mimeType: metaJson['mimeType'] as String? ?? 'application/octet-stream',
        parents: (metaJson['parents'] as List? ?? []).map((e) => e.toString()).toList(),
        appProperties: appProps,
        bytes: binaryPayload,
        createdTime: now,
        modifiedTime: now,
      );
      entries[id] = entry;

      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'id': entry.id,
        'name': entry.name,
        'mimeType': entry.mimeType,
        'parents': entry.parents,
      }));
      await req.response.close();
      return;
    }

    // 2. Folder creation: POST /drive/v3/files
    if (req.method == 'POST' && path == '/drive/v3/files') {
      final metaJson = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
      final id = 'drv_folder_${_nextId++}';
      final now = DateTime.now().toUtc();
      final entry = _StoredDriveEntry(
        id: id,
        name: metaJson['name'] as String,
        mimeType: metaJson['mimeType'] as String? ?? 'application/vnd.google-apps.folder',
        parents: (metaJson['parents'] as List? ?? ['root']).map((e) => e.toString()).toList(),
        appProperties: const {},
        bytes: const [],
        createdTime: now,
        modifiedTime: now,
      );
      entries[id] = entry;

      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'id': entry.id,
        'name': entry.name,
        'mimeType': entry.mimeType,
        'parents': entry.parents,
      }));
      await req.response.close();
      return;
    }

    // 3. Query / list files: GET /drive/v3/files
    if (req.method == 'GET' && path == '/drive/v3/files') {
      final q = req.uri.queryParameters['q'] ?? '';
      final filtered = _queryEntries(q);
      filtered.sort((a, b) => b.createdTime.compareTo(a.createdTime));

      final pageTokenStr = req.uri.queryParameters['pageToken'];
      final startOffset = int.tryParse(pageTokenStr ?? '0') ?? 0;
      final pageLimit = listPageSize ?? filtered.length;
      final endOffset = (startOffset + pageLimit) > filtered.length
          ? filtered.length
          : (startOffset + pageLimit);
      final pageSlice = startOffset < filtered.length
          ? filtered.sublist(startOffset, endOffset)
          : <_StoredDriveEntry>[];
      final nextToken =
          endOffset < filtered.length ? endOffset.toString() : null;

      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'files': pageSlice
            .map((e) => {
                  'id': e.id,
                  'name': e.name,
                  'size': e.bytes.length.toString(),
                  'createdTime': e.createdTime.toUtc().toIso8601String(),
                  'modifiedTime': e.modifiedTime.toUtc().toIso8601String(),
                  'appProperties': e.appProperties,
                  'parents': e.parents,
                })
            .toList(),
        if (nextToken != null) 'nextPageToken': nextToken,
      }));
      await req.response.close();
      return;
    }

    // 4. Single-file endpoints: /drive/v3/files/<id>
    if (path.startsWith('/drive/v3/files/')) {
      final fileId = path.substring('/drive/v3/files/'.length);
      final entry = entries[fileId];

      if (req.method == 'GET') {
        if (entry == null || entry.trashed) {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        final alt = req.uri.queryParameters['alt'];
        if (alt == 'media') {
          final bytesToSend = List<int>.from(entry.bytes);
          if (corruptNextMediaDownload && bytesToSend.isNotEmpty) {
            corruptNextMediaDownload = false;
            bytesToSend[bytesToSend.length - 1] ^= 0xFF;
          }
          req.response.statusCode = 200;
          req.response.add(bytesToSend);
          await req.response.close();
          return;
        } else {
          if (failMetadataGetWith404) {
            req.response.statusCode = 404;
            await req.response.close();
            return;
          }
          if (failMetadataGetWith500) {
            req.response.statusCode = 500;
            await req.response.close();
            return;
          }
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'id': entry.id,
            'name': entry.name,
            'appProperties': entry.appProperties,
          }));
          await req.response.close();
          return;
        }
      }

      if (req.method == 'DELETE') {
        if (entry == null || entry.trashed) {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        entries.remove(fileId);
        req.response.statusCode = 204;
        await req.response.close();
        return;
      }
    }

    req.response.statusCode = 404;
    await req.response.close();
  }

  List<_StoredDriveEntry> _queryEntries(String q) {
    final nameMatch = RegExp(r"name = '([^']*)'").firstMatch(q);
    final parentMatch = RegExp(r"'([^']*)' in parents").firstMatch(q);
    final wantsFolders = q.contains("mimeType = 'application/vnd.google-apps.folder'");
    final excludesFolders = q.contains("mimeType != 'application/vnd.google-apps.folder'");

    return entries.values.where((e) {
      if (e.trashed) return false;
      if (nameMatch != null && e.name != nameMatch.group(1)) return false;
      if (parentMatch != null && !e.parents.contains(parentMatch.group(1))) return false;
      if (wantsFolders && !e.isFolder) return false;
      if (excludesFolders && e.isFolder) return false;
      return true;
    }).toList();
  }

  (List<int>, List<int>) _parseMultipartRelated(List<int> body, String boundary) {
    final delimiter = utf8.encode('--$boundary\r\n');
    final partSep = utf8.encode('\r\n--$boundary\r\n');
    final endMarker = utf8.encode('\r\n--$boundary--\r\n');
    final headerEnd = utf8.encode('\r\n\r\n');

    final p1Start = _indexOfBytes(body, delimiter, 0);
    if (p1Start < 0) throw const FormatException('Missing first multipart boundary');
    final p1HeadersEnd = _indexOfBytes(body, headerEnd, p1Start + delimiter.length);
    final p1BodyStart = p1HeadersEnd + headerEnd.length;
    final p2Boundary = _indexOfBytes(body, partSep, p1BodyStart);
    final part1Bytes = body.sublist(p1BodyStart, p2Boundary);

    final p2HeadersEnd = _indexOfBytes(body, headerEnd, p2Boundary + partSep.length);
    final p2BodyStart = p2HeadersEnd + headerEnd.length;
    final endPos = _indexOfBytes(body, endMarker, p2BodyStart);
    final part2Bytes = body.sublist(p2BodyStart, endPos);

    return (part1Bytes, part2Bytes);
  }

  int _indexOfBytes(List<int> haystack, List<int> needle, int start) {
    for (var i = start; i <= haystack.length - needle.length; i++) {
      var match = true;
      for (var j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) {
          match = false;
          break;
        }
      }
      if (match) return i;
    }
    return -1;
  }
}

class _NativeHttpOverrides extends HttpOverrides {}

/// Custom [HttpClient] routing `https://www.googleapis.com/...` calls to the
/// local [LoopbackGoogleDriveServer] while optionally simulating socket failure.
class LoopbackRoutingHttpClient implements HttpClient {
  final int targetPort;
  final HttpClient _inner = HttpOverrides.runWithHttpOverrides(
    () => HttpClient()..idleTimeout = const Duration(milliseconds: 100),
    _NativeHttpOverrides(),
  );
  bool throwSocketErrorOnNextOpen = false;
  bool alwaysThrowSocketError = false;
  int openUrlCount = 0;

  LoopbackRoutingHttpClient(this.targetPort);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    openUrlCount++;
    if (alwaysThrowSocketError) {
      throw const SocketException('Simulated offline network failure');
    }
    if (throwSocketErrorOnNextOpen) {
      throwSocketErrorOnNextOpen = false;
      throw const SocketException('Simulated transient network failure');
    }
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
  void close({bool force = false}) {
    _inner.close(force: force);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// ── Test Infrastructure: Stateful Fake GoogleSignIn ─────────────────────────

// ignore: must_be_immutable
class FakeGoogleAccount implements GoogleSignInAccount {
  @override
  final String email;
  @override
  final String id;
  @override
  final String? displayName;
  @override
  final String? photoUrl = null;

  String? accessToken;
  int clearAuthCacheCalls = 0;

  late final FakeGoogleAuthorizationClient _authClient =
      FakeGoogleAuthorizationClient(owner: this);

  FakeGoogleAccount({
    this.email = 'qa.user@example.com',
    this.id = 'google_sub_qa_001',
    this.displayName = 'QA Auditor',
    String? accessToken,
  }) : accessToken = accessToken ?? 'ya29.valid_qa_token';

  @override
  GoogleSignInAuthentication get authentication =>
      const GoogleSignInAuthentication(idToken: 'eyJ.qa.id_token');

  @override
  GoogleSignInAuthorizationClient get authorizationClient => _authClient;
}

class FakeGoogleAuthorizationClient implements GoogleSignInAuthorizationClient {
  final FakeGoogleAccount? owner;
  final StatefulFakeGoogleSignIn? controller;

  FakeGoogleAuthorizationClient({this.owner, this.controller});

  @override
  Future<GoogleSignInClientAuthorization?> authorizationForScopes(
    List<String> scopes,
  ) async {
    controller?.authorizationForScopesCount++;
    if (controller?.throwOnAuthorizationCheck != null) {
      throw controller!.throwOnAuthorizationCheck!;
    }
    final acct = owner ?? controller?.activeAccount;
    if (acct == null) {
      throw const GoogleSignInException(
        code: GoogleSignInExceptionCode.userMismatch,
        description: 'SIGN_IN_REQUIRED',
      );
    }
    if (controller != null && !controller!.grantedDriveScope) {
      return null;
    }
    final token = acct.accessToken;
    if (token == null || token.isEmpty) return null;
    return GoogleSignInClientAuthorization(accessToken: token);
  }

  @override
  Future<GoogleSignInClientAuthorization> authorizeScopes(
    List<String> scopes,
  ) async {
    controller?.authorizeScopesCount++;
    controller?.requestedScopeHistory.addAll(scopes);
    final acct = owner ?? controller?.activeAccount;
    if (acct == null) {
      throw const GoogleSignInException(
        code: GoogleSignInExceptionCode.userMismatch,
        description: 'SIGN_IN_REQUIRED',
      );
    }
    if (controller != null && !controller!.authorizeScopesShouldGrant) {
      throw const GoogleSignInException(
        code: GoogleSignInExceptionCode.canceled,
        description: 'Drive authorization denied by user',
      );
    }
    if (controller != null) {
      controller!.grantedDriveScope = true;
    }
    acct.accessToken ??= 'ya29.valid_qa_token';
    return GoogleSignInClientAuthorization(accessToken: acct.accessToken!);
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
    final acct = owner ?? controller?.activeAccount;
    acct?.clearAuthCacheCalls++;
  }
}

class StatefulFakeGoogleSignIn implements GoogleSignIn {
  FakeGoogleAccount? activeAccount;
  FakeGoogleAccount? accountOnSignIn;
  bool grantedDriveScope;
  bool authorizeScopesShouldGrant;
  PlatformException? throwOnAuthorizationCheck;
  List<String> requestedScopeHistory = [];
  int authenticateCount = 0;
  int authorizationForScopesCount = 0;
  int authorizeScopesCount = 0;

  late final FakeGoogleAuthorizationClient _authClient =
      FakeGoogleAuthorizationClient(controller: this);

  StatefulFakeGoogleSignIn({
    this.activeAccount,
    this.accountOnSignIn,
    this.grantedDriveScope = true,
    bool? requestScopesShouldGrant,
    bool? authorizeScopesShouldGrant,
  }) : authorizeScopesShouldGrant =
            authorizeScopesShouldGrant ?? requestScopesShouldGrant ?? true;

  @override
  Future<GoogleSignInAccount> authenticate({
    List<String> scopeHint = const [],
  }) async {
    authenticateCount++;
    activeAccount ??= accountOnSignIn;
    if (activeAccount == null) {
      throw const GoogleSignInException(
        code: GoogleSignInExceptionCode.canceled,
        description: 'No account',
      );
    }
    return activeAccount!;
  }

  @override
  GoogleSignInAuthorizationClient get authorizationClient => _authClient;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class NoOpAutoBackupScheduler extends AutoBackupScheduler {
  NoOpAutoBackupScheduler() : super(sessionManager: SessionManager());
  @override
  Future<void> initialize({Function? customCallbackDispatcher}) async {}
  @override
  Future<void> handleFrequencyChanged(String userId) async {}
  @override
  Future<bool> scheduleForUser(String userId) async => false;
  @override
  Future<void> cancelForUser(String userId) async {}
}

// ── Main QA Audit Test Suite ─────────────────────────────────────────────────

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory isolatedRootDir;
  late Directory testWorkDir;
  late Directory backupDir;
  late Directory docsDir;

  late DatabaseService dbService;
  late SessionManager sessionManager;
  late SqliteFoldersRepository foldersRepo;
  late SqliteNotesRepository notesRepo;
  late SqliteTasksRepository tasksRepo;
  late SqliteUserIdentityRepository identityRepo;
  late BackupEngine backupEngine;
  late RestoreEngine restoreEngine;
  late LoopbackGoogleDriveServer driveServer;

  final secureStorageStore = <String, String>{};

  setUpAll(() async {
    isolatedRootDir = Directory.systemTemp.createTempSync('quicknotes_qa_audit_root_');
    SharedPreferences.setMockInitialValues({});

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async => isolatedRootDir.path,
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall call) async {
        final args = Map<String, dynamic>.from(call.arguments as Map? ?? {});
        switch (call.method) {
          case 'write':
            secureStorageStore[args['key'] as String] = args['value'] as String;
            return null;
          case 'read':
            return secureStorageStore[args['key'] as String];
          case 'delete':
            secureStorageStore.remove(args['key'] as String);
            return null;
          case 'deleteAll':
            secureStorageStore.clear();
            return null;
          default:
            return null;
        }
      },
    );

    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;

    driveServer = LoopbackGoogleDriveServer();
    await driveServer.start();
  });

  tearDownAll(() async {
    await driveServer.stop();
    if (isolatedRootDir.existsSync()) {
      try {
        isolatedRootDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    secureStorageStore.clear();
    driveServer.reset();

    testWorkDir = Directory(
        p.join(isolatedRootDir.path, 'run_${DateTime.now().microsecondsSinceEpoch}'))
      ..createSync(recursive: true);
    backupDir = Directory(p.join(testWorkDir.path, 'backups'))
      ..createSync(recursive: true);
    docsDir = Directory(p.join(testWorkDir.path, 'docs'))
      ..createSync(recursive: true);

    BackupOperationLock().resetLocalState();
    BackupOperationLock().setCustomLockFile(File(p.join(testWorkDir.path, 'op.lock')));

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
    foldersRepo = SqliteFoldersRepository(dbService: dbService);
    notesRepo = SqliteNotesRepository(dbService: dbService);
    tasksRepo = SqliteTasksRepository(dbService: dbService);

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

  Future<String> setupGoogleUser({
    String providerUserId = 'google_sub_qa_001',
    String email = 'qa.user@example.com',
    String displayName = 'QA User',
    String accessToken = 'ya29.valid_qa_token',
    String idToken = 'eyJ.id.token.secret',
  }) async {
    final userId = await identityRepo.createCanonicalUserWithIdentity(
      provider: 'google',
      providerUserId: providerUserId,
      email: email,
      displayName: displayName,
    );
    await sessionManager.saveSession(
      userId: userId,
      sessionType: SessionType.google,
      accessToken: accessToken,
      idToken: idToken,
    );
    return userId;
  }

  group('A. Backup Architecture, Determinism & Format Checks', () {
    test('A1 [P0-4 FIXED]. BackupIntegrity.sha256Bytes matches NIST FIPS 180-4 / package:crypto SHA-256 and isolates legacy pre-P0-4 digest', () {
      final inputs = <List<int>>[
        utf8.encode(''),
        utf8.encode('QuickNotes Backup Integrity Audit'),
        utf8.encode('नमस्ते दुनिया 🚀🔐 தமிழ் ©™€₹'),
        List<int>.generate(4096, (i) => (i * 31 + 7) & 0xFF),
      ];

      for (final data in inputs) {
        final standardSha256 = crypto.sha256.convert(data).toString();
        final actualSha256 = BackupIntegrity.sha256Bytes(data);
        expect(actualSha256, equals(standardSha256),
            reason: 'P0-4 fixed BackupIntegrity.sha256Bytes to match NIST FIPS 180-4 SHA-256');
        expect(BackupIntegrity.legacyPreP04Sha256Bytes(data),
            isNot(equals(standardSha256)),
            reason: 'Legacy pre-P0-4 hasher remains isolated solely for old backup restore compatibility');
      }
      // Deterministic standard NIST SHA-256 vector for "abc":
      expect(
        BackupIntegrity.sha256Bytes(utf8.encode('abc')),
        equals('ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'),
      );
    });

    test('A2. Manifest & payload JSON serialization is deterministic regardless of input list or key order', () {
      final t1 = DateTime.utc(2026, 6, 1, 10, 0, 0);
      final t2 = DateTime.utc(2026, 6, 1, 11, 0, 0);

      final f1 = Folder(id: 'f_2', name: 'Beta', createdAt: t1, updatedAt: t1);
      final f2 = Folder(id: 'f_1', name: 'Alpha', createdAt: t1, updatedAt: t1);
      expect(BackupSerializer.serializeFolders([f1, f2]),
          equals(BackupSerializer.serializeFolders([f2, f1])));

      final n1 = Note(
          id: 'n_b', title: 'B', content: 'C2', tags: ['z', 'a'], attachments: [],
          createdAt: t1, updatedAt: t2, colorValue: 0xFF000000);
      final n2 = Note(
          id: 'n_a', title: 'A', content: 'C1', tags: ['a', 'z'], attachments: [],
          createdAt: t1, updatedAt: t2, colorValue: 0xFFFFFFFF);
      expect(BackupSerializer.serializeNotes([n1, n2]),
          equals(BackupSerializer.serializeNotes([n2, n1])));

      final mA = BackupManifest(
        backupId: 'bkp_1',
        createdAt: t1,
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h'),
        contents: BackupContentCounts(folders: 2, notes: 2, tasks: 0, attachments: 0),
        checksums: {'data/notes.json': 'aaa', 'manifest': 'stale_value'},
      );
      final mB = BackupManifest(
        backupId: 'bkp_1',
        createdAt: t1,
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h'),
        contents: BackupContentCounts(folders: 2, notes: 2, tasks: 0, attachments: 0),
        checksums: {'manifest': 'different_value', 'data/notes.json': 'aaa'},
      );
      expect(mA.computeManifestChecksum(), equals(mB.computeManifestChecksum()));
    });

    test('A3 & A4. Empty database produces valid deterministic-named .qnb archive and restores cleanly', () async {
      await setupGoogleUser();

      final result = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );

      expect(result.success, isTrue);
      expect(result.noteCount, equals(0));
      expect(result.folderCount, equals(0));
      expect(result.taskCount, equals(0));
      expect(result.attachmentCount, equals(0));

      final filename = p.basename(result.filePath!);
      expect(
        RegExp(r'^quick_notes_backup_\d{8}_\d{6}\.qnb$').hasMatch(filename),
        isTrue,
        reason: 'Filename $filename must match quick_notes_backup_yyyyMMdd_HHmmss.qnb',
      );

      final zipBytes = File(result.filePath!).readAsBytesSync();
      final decoded = BackupArchiveInput.fromZipBytes(zipBytes);
      final check = await BackupValidator.validate(archiveInput: decoded);
      expect(check.isValid, isTrue);

      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: result.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue);
      expect(restoreRes.noteCount, equals(0));
    });

    test('A5. Large note (>1.5 MB) and large volume (400 notes) backup + restore fidelity', () async {
      final userId = await setupGoogleUser();
      final largeText = 'L' * (1500 * 1024); // ~1.5 MB single note

      final db = await dbService.database;
      await db.transaction((txn) async {
        final hugeNote = Note(
          id: 'note_huge',
          userId: userId,
          title: 'Huge Note 1.5MB',
          content: largeText,
          tags: const ['large'],
          attachments: const [],
          createdAt: DateTime.utc(2026, 1, 1),
          updatedAt: DateTime.utc(2026, 1, 2),
          colorValue: 0xFFFFFFFF,
        );
        await txn.insert('notes', hugeNote.toMap());

        for (var i = 0; i < 399; i++) {
          final n = Note(
            id: 'bulk_note_$i',
            userId: userId,
            title: 'Note #$i',
            content: 'Line 1 #$i\nLine 2',
            tags: ['tag_${i % 5}'],
            attachments: const [],
            createdAt: DateTime.utc(2026, 1, 1, 0, i % 60),
            updatedAt: DateTime.utc(2026, 1, 2, 0, i % 60),
            colorValue: 0xFFFFFFFF,
          );
          await txn.insert('notes', n.toMap());
        }
      });

      final sw = Stopwatch()..start();
      final backupRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      sw.stop();

      expect(backupRes.success, isTrue);
      expect(backupRes.noteCount, equals(400));
      expect(sw.elapsedMilliseconds, lessThan(15000));

      // Wipe and restore
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);
      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: backupRes.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue);
      expect(restoreRes.noteCount, equals(400));

      final restoredHuge = await notesRepo.getNoteById('note_huge');
      expect(restoredHuge, isNotNull);
      expect(restoredHuge!.content.length, equals(largeText.length));
    });

    test('A6 [P0-3 FIXED]. Unicode & emoji attachment survives file:// and attachment:// backup, ZIP UTF-8 encoding, validation, and restore with identical bytes', () async {
      final userId = await setupGoogleUser();
      const unicodeFileName = 'फोटो_नमस्ते_📸.png';
      final imagesDir = Directory(p.join(docsDir.path, 'images'))..createSync(recursive: true);
      const originalBytes = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
      final imgFile = File(p.join(imagesDir.path, unicodeFileName))
        ..writeAsBytesSync(originalBytes);

      // Part A: `file://` URI normalizes cleanly without percent-encoding corruption -> backup + validate + restore
      await notesRepo.insertNote(Note(
        id: 'n_unicode_file_uri',
        userId: userId,
        title: 'Unicode File URI Note',
        content: '![alt](file://${imgFile.path})',
        tags: const [],
        attachments: [
          {'id': 'att_u1', 'path': 'file://${imgFile.path}'}
        ],
        createdAt: DateTime.utc(2026, 2, 1),
        updatedAt: DateTime.utc(2026, 2, 1),
        colorValue: 0xFFFFFFFF,
      ));
      final uriCreateRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(uriCreateRes.success, isTrue, reason: uriCreateRes.error);

      final uriZipEntries =
          ZipDecoder.decode(File(uriCreateRes.filePath!).readAsBytesSync());
      expect(
        uriZipEntries.any((e) => e.name == 'attachments/$unicodeFileName'),
        isTrue,
      );

      await notesRepo.deleteNote('n_unicode_file_uri');
      imagesDir.deleteSync(recursive: true);
      final uriRestoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: uriCreateRes.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(uriRestoreRes.success, isTrue, reason: uriRestoreRes.error?.message);
      expect(await notesRepo.getNoteById('n_unicode_file_uri'), isNotNull);
      final restoredFromUri = File(p.join(docsDir.path, 'images', unicodeFileName));
      expect(restoredFromUri.existsSync(), isTrue);
      expect(
        crypto.sha256.convert(restoredFromUri.readAsBytesSync()).toString(),
        equals(crypto.sha256.convert(originalBytes).toString()),
      );

      // Part B: Direct `attachment://$unicodeFileName` round-trips identically
      await notesRepo.deleteNote('n_unicode_file_uri');
      await notesRepo.insertNote(Note(
        id: 'n_unicode_img',
        userId: userId,
        title: 'Unicode Image Note',
        content: '![alt](attachment://$unicodeFileName)',
        tags: const [],
        attachments: const [
          {'id': 'att_u2', 'path': 'attachment://$unicodeFileName'}
        ],
        createdAt: DateTime.utc(2026, 2, 1),
        updatedAt: DateTime.utc(2026, 2, 1),
        colorValue: 0xFFFFFFFF,
      ));

      final createRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(createRes.success, isTrue, reason: createRes.error);

      final zipEntries = ZipDecoder.decode(File(createRes.filePath!).readAsBytesSync());
      final attEntry = zipEntries.firstWhere((e) => e.name.startsWith('attachments/'));
      expect(attEntry.name, equals('attachments/$unicodeFileName'));

      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: createRes.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue, reason: restoreRes.error?.message);
      final restoredAtt = File(p.join(docsDir.path, 'images', unicodeFileName));
      expect(restoredAtt.existsSync(), isTrue);
      expect(
        crypto.sha256.convert(restoredAtt.readAsBytesSync()).toString(),
        equals(crypto.sha256.convert(originalBytes).toString()),
      );
    });

    test('A7 [P0-3 FIXED]. Attachment filename with whitespace succeeds via file:// and attachment:// end-to-end', () async {
      final userId = await setupGoogleUser();
      const spacedFilename = 'my holiday photo.png';
      final imagesDir = Directory(p.join(docsDir.path, 'images'))..createSync(recursive: true);
      const originalBytes = [0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4];
      final imgFile = File(p.join(imagesDir.path, spacedFilename))
        ..writeAsBytesSync(originalBytes);

      // Part A: `file://` URI preserves original space filename across backup & restore
      await notesRepo.insertNote(Note(
        id: 'n_spaced_file_uri',
        userId: userId,
        title: 'Spaced URI Note',
        content: 'Look: ![pic](file://${imgFile.path})',
        tags: const [],
        attachments: [
          {'id': 'att_sp1', 'path': 'file://${imgFile.path}'}
        ],
        createdAt: DateTime.utc(2026, 2, 1),
        updatedAt: DateTime.utc(2026, 2, 1),
        colorValue: 0xFFFFFFFF,
      ));
      final resUri = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(resUri.success, isTrue, reason: resUri.error);

      final restoreUriRes = await restoreEngine.restoreFromBackup(
        backupFilePath: resUri.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreUriRes.success, isTrue, reason: restoreUriRes.error?.message);

      // Part B: Direct `attachment://my holiday photo.png` validates cleanly without regex \s truncation
      await notesRepo.deleteNote('n_spaced_file_uri');
      await notesRepo.insertNote(Note(
        id: 'n_spaced_att',
        userId: userId,
        title: 'Spaced Attachment Note',
        content: 'Look: ![pic](attachment://$spacedFilename)',
        tags: const [],
        attachments: const [
          {'id': 'att_sp2', 'path': 'attachment://$spacedFilename'}
        ],
        createdAt: DateTime.utc(2026, 2, 1),
        updatedAt: DateTime.utc(2026, 2, 1),
        colorValue: 0xFFFFFFFF,
      ));
      final resAtt = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(resAtt.success, isTrue, reason: resAtt.error);
      expect(resAtt.validationResult?.isValid, isTrue);

      await notesRepo.deleteNote('n_spaced_att');
      imagesDir.deleteSync(recursive: true);
      final restoreAttRes = await restoreEngine.restoreFromBackup(
        backupFilePath: resAtt.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreAttRes.success, isTrue, reason: restoreAttRes.error?.message);
      expect(await notesRepo.getNoteById('n_spaced_att'), isNotNull);
      final restoredFile = File(p.join(docsDir.path, 'images', spacedFilename));
      expect(restoredFile.existsSync(), isTrue);
      expect(
        crypto.sha256.convert(restoredFile.readAsBytesSync()).toString(),
        equals(crypto.sha256.convert(originalBytes).toString()),
      );
    });

    test('A8 [P1-F FIXED]. BackupFormat.defaultAppVersion matches app release version 1.1.8+10 while formatVersion stays 1', () async {
      await setupGoogleUser();
      final res = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(res.success, isTrue);
      expect(res.validationResult!.manifest!.appVersion, equals('1.1.8+10'));
      expect(res.validationResult!.manifest!.formatVersion, equals(1));
    });
  });

  group('B. Full Data Fidelity Round-Trip (Backup -> Drive Upload -> Discovery -> Download -> Wipe -> Restore)', () {
    test('B1. Complete fidelity for notes, folders, recurring tasks, unicode, emojis, attachments (ASCII) & DB state', () async {
      final userId = await setupGoogleUser();
      final imagesDir = Directory(p.join(docsDir.path, 'images'))..createSync(recursive: true);
      final img1Bytes = List<int>.generate(256, (i) => i);
      final img2Bytes = List<int>.generate(512, (i) => (i * 3) & 0xFF);
      final img1File = File(p.join(imagesDir.path, 'photo_one.png'))..writeAsBytesSync(img1Bytes);
      final img2File = File(p.join(imagesDir.path, 'photo-2_special!.jpg'))..writeAsBytesSync(img2Bytes);

      final createdUtc = DateTime.utc(2026, 3, 10, 9, 30, 0);
      final updatedUtc = DateTime.utc(2026, 3, 12, 14, 15, 0);

      // Folders: root, nested child, empty special-char folder, deleted folder
      final fRoot = Folder(
        id: 'fld_root', userId: userId, name: 'Work & Projects 📁',
        createdAt: createdUtc, updatedAt: updatedUtc, colorHex: '#FF5733', sticker: 'briefcase',
      );
      final fChild = Folder(
        id: 'fld_child', userId: userId, name: 'Q4 — हिन्दी / தமிழ்', parentId: 'fld_root',
        createdAt: createdUtc, updatedAt: updatedUtc, colorHex: '#34C759',
      );
      final fEmpty = Folder(
        id: 'fld_empty', userId: userId, name: r'Empty $pecial #Folder @!',
        createdAt: createdUtc, updatedAt: updatedUtc,
      );
      await foldersRepo.insertFolder(fRoot);
      await foldersRepo.insertFolder(fChild);
      await foldersRepo.insertFolder(fEmpty);

      // Notes covering every required fidelity category
      final nPlain = Note(
        id: 'note_plain', userId: userId, folderId: 'fld_root',
        title: 'Plain & Punctuation: <>"\'\\;!?@#\$%^&*()',
        content: 'Simple plain text line 1.\nLine 2 ©™€₹ — em-dash.',
        tags: ['alpha', 'qa'], attachments: const [],
        createdAt: createdUtc, updatedAt: updatedUtc, colorValue: 0xFFFFF8E1,
        isPinned: true, isFavorite: true,
        paperGuideType: 'grid_medium', paperGuideVisible: true,
        paperGuideHeight: 1.5, paperGuideOpacity: 0.4, paperGuideColor: 2,
      );
      final nRichAndImages = Note(
        id: 'note_rich_img', userId: userId, folderId: 'fld_child',
        title: 'Unicode & Images 🚀 नमस्ते வணக்கம் 你好',
        content: '# Heading 1\n**Bold** _Italic_ `code`\n- [x] Done item\n- [ ] Open item\n\n'
            '![First](file://${img1File.path})\n\nMultiline 🚀🔐\n\n![Second](file://${img2File.path})',
        tags: ['unicode', 'images'],
        attachments: [
          {'id': 'att1', 'path': 'file://${img1File.path}'},
          {'id': 'att2', 'path': 'file://${img2File.path}'},
        ],
        createdAt: createdUtc, updatedAt: updatedUtc, colorValue: 0xFFE3F2FD,
        isHabit: true, habitRecurrence: 'daily', habitStreak: 7,
        habitLastCompleted: DateTime.utc(2026, 3, 12),
      );
      final nEmpty = Note(
        id: 'note_empty', userId: userId, title: '', content: '',
        tags: const [], attachments: const [],
        createdAt: createdUtc, updatedAt: updatedUtc, colorValue: 0xFFFFFFFF,
      );
      final nDeleted = Note(
        id: 'note_trashed', userId: userId, title: 'Trashed Note', content: 'In bin',
        tags: const [], attachments: const [],
        createdAt: createdUtc, updatedAt: updatedUtc, colorValue: 0xFFFFFFFF,
        isDeleted: true, deletedAt: updatedUtc,
      );

      for (final n in [nPlain, nRichAndImages, nEmpty, nDeleted]) {
        await notesRepo.insertNote(n);
      }

      // Tasks: pending, completed, with dates/reminder, recurring w/ completedDates, unusual chars
      final tPending = TaskItem(
        id: 'tsk_pending', userId: userId, folderId: 'fld_root',
        title: 'Pending: Review नमस्ते ©™ 🚀',
        description: 'Multi\nline desc',
        dueDate: DateTime.utc(2026, 4, 1, 18, 0),
        startTime: DateTime.utc(2026, 4, 1, 17, 0),
        endTime: DateTime.utc(2026, 4, 1, 18, 0),
        priority: 'High', status: TaskStatus.scheduled,
        reminderEnabled: true, reminderMode: ReminderMode.alarm,
        reminderTime: DateTime.utc(2026, 4, 1, 16, 45),
        notificationId: 8888,
      );
      final tCompleted = TaskItem(
        id: 'tsk_done', userId: userId,
        title: 'Completed Task',
        dueDate: DateTime.utc(2026, 3, 5, 12, 0),
        priority: 'Medium', status: TaskStatus.completed,
        completedAt: DateTime.utc(2026, 3, 5, 13, 0),
      );
      final tRecurring = TaskItem(
        id: 'tsk_rec', userId: userId, folderId: 'fld_child',
        title: 'Recurring Task',
        dueDate: DateTime.utc(2026, 3, 1, 9, 0),
        priority: 'Low', status: TaskStatus.scheduled,
        repeatRule: RepeatRule.weekly, isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.weekly, interval: 2,
          excludedDates: ['2026-03-15'],
        ),
        completedDates: const ['2026-03-01'],
        notificationId: 7777,
      );
      for (final t in [tPending, tCompleted, tRecurring]) {
        await tasksRepo.insertTask(t);
      }

      // STEP 1/2: Snapshot DB before backup
      final beforeSnapshot = await dbService.getBackupSnapshot(userId);
      expect(beforeSnapshot.folders.length, equals(3));
      expect(beforeSnapshot.notes.length, equals(4));
      expect(beforeSnapshot.tasks.length, equals(3));

      // STEP 3: Create backup + Upload via GoogleDriveBackupService -> Loopback Drive Server
      final fakeGoogle = StatefulFakeGoogleSignIn(activeAccount: FakeGoogleAccount());
      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle,
        httpClient: httpClient,
        sessionManager: sessionManager,
      );

      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(bkpRes.success, isTrue);

      final uploadedMeta = await driveService.uploadBackup(
        localBackupFile: File(bkpRes.filePath!),
        manifest: bkpRes.validationResult!.manifest!,
      );
      expect(uploadedMeta.remoteFileId, isNotEmpty);

      // STEP 4: Confirm discovery via listBackups + download + deep container/integrity verification
      final discovered = await driveService.listBackups();
      expect(discovered.length, equals(1));
      expect(discovered.first.remoteFileId, equals(uploadedMeta.remoteFileId));
      expect(discovered.first.fileName, endsWith('.qnb'));
      expect(discovered.first.noteCount, equals(4));
      expect(discovered.first.folderCount, equals(3));
      expect(discovered.first.taskCount, equals(3));
      expect(discovered.first.attachmentCount, equals(2));

      final downloadedQnb = File(p.join(testWorkDir.path, 'downloaded_verify.qnb'));
      await driveService.downloadBackup(
        remoteFileId: uploadedMeta.remoteFileId,
        destinationLocalFile: downloadedQnb,
      );
      expect(downloadedQnb.existsSync(), isTrue);

      final decodedInput = BackupArchiveInput.fromZipBytes(downloadedQnb.readAsBytesSync());
      final postUploadValidation = await BackupValidator.validate(archiveInput: decodedInput);
      expect(postUploadValidation.isValid, isTrue);

      // STEP 5: Destructive wipe + insert junk data + delete local attachments
      final db = await dbService.database;
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);
      await db.delete('folders', where: 'userId = ?', whereArgs: [userId]);
      await db.delete('tasks', where: 'userId = ?', whereArgs: [userId]);
      await db.delete('sync_outbox', where: 'userId = ?', whereArgs: [userId]);
      await notesRepo.insertNote(Note(
        id: 'junk_note', userId: userId, title: 'Junk', content: 'Must disappear',
        tags: const [], attachments: const [],
        createdAt: DateTime.utc(2026, 5, 1), updatedAt: DateTime.utc(2026, 5, 1), colorValue: 0,
      ));
      img1File.deleteSync();
      img2File.deleteSync();

      // STEP 6/7/8: Restore from downloaded Drive backup & verify field-for-field
      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: downloadedQnb.path,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue);
      expect(restoreRes.verificationPassed, isTrue);
      expect(restoreRes.noteCount, equals(4));
      expect(restoreRes.folderCount, equals(3));
      expect(restoreRes.taskCount, equals(3));
      expect(restoreRes.attachmentCount, equals(2));

      // Verify restored DB
      final afterSnapshot = await dbService.getBackupSnapshot(userId);
      expect(afterSnapshot.folders.length, equals(3));
      expect(afterSnapshot.notes.length, equals(4));
      expect(afterSnapshot.tasks.length, equals(3));
      expect(afterSnapshot.notes.any((n) => n.id == 'junk_note'), isFalse);

      // Verify folder parent relationship & metadata
      final rChild = afterSnapshot.folders.firstWhere((f) => f.id == 'fld_child');
      expect(rChild.parentId, equals('fld_root'));
      expect(rChild.name, equals('Q4 — हिन्दी / தமிழ்'));
      final rRoot = afterSnapshot.folders.firstWhere((f) => f.id == 'fld_root');
      expect(rRoot.colorHex, equals('#FF5733'));
      expect(rRoot.sticker, equals('briefcase'));

      // Verify notes fidelity (Unicode, tags sorted/present, PaperGuide, habits, soft-delete)
      final rPlain = afterSnapshot.notes.firstWhere((n) => n.id == 'note_plain');
      expect(rPlain.title, equals(nPlain.title));
      expect(rPlain.content, equals(nPlain.content));
      expect(rPlain.isPinned, isTrue);
      expect(rPlain.isFavorite, isTrue);
      expect(rPlain.paperGuideType, equals('grid_medium'));
      expect(rPlain.paperGuideVisible, isTrue);
      expect(rPlain.paperGuideHeight, closeTo(1.5, 0.001));
      expect(rPlain.folderId, equals('fld_root'));

      final rEmpty = afterSnapshot.notes.firstWhere((n) => n.id == 'note_empty');
      expect(rEmpty.title, isEmpty);
      expect(rEmpty.content, isEmpty);

      final rDel = afterSnapshot.notes.firstWhere((n) => n.id == 'note_trashed');
      expect(rDel.isDeleted, isTrue);

      // Verify tasks & notificationId reset invariant
      final rPend = afterSnapshot.tasks.firstWhere((t) => t.id == 'tsk_pending');
      expect(rPend.title, equals(tPending.title));
      expect(rPend.notificationId, equals(0), reason: 'notificationId must reset to 0 on restore');
      expect(rPend.reminderTime?.toUtc(), equals(DateTime.utc(2026, 4, 1, 16, 45)));
      expect(rPend.folderId, equals('fld_root'));

      final rRec = afterSnapshot.tasks.firstWhere((t) => t.id == 'tsk_rec');
      expect(rRec.recurrence?.excludedDates, equals(['2026-03-15']));
      expect(rRec.completedDates, equals(['2026-03-01']));

      // Verify attachment binaries restored on disk
      expect(File(p.join(imagesDir.path, 'photo_one.png')).readAsBytesSync(), equals(img1Bytes));
      expect(File(p.join(imagesDir.path, 'photo-2_special!.jpg')).readAsBytesSync(), equals(img2Bytes));

      // Verify note URIs in SQLite remain `attachment://` (critical for Defect #4 check!)
      final rImgNote = afterSnapshot.notes.firstWhere((n) => n.id == 'note_rich_img');
      expect(rImgNote.content, contains('attachment://photo_one.png'));
      expect(rImgNote.attachments.first['path'], equals('attachment://photo_one.png'));
    });

    test('B2 [M8-B FIXED]. Pre-restore pending sync_outbox events for active user are cleared by RestoreEngine overwrite', () async {
      final userId = await setupGoogleUser();
      await notesRepo.insertNote(Note(
        id: 'n_before', userId: userId, title: 'Original', content: 'Body',
        tags: const [], attachments: const [],
        createdAt: DateTime.utc(2026, 1, 1), updatedAt: DateTime.utc(2026, 1, 1), colorValue: 0xFFFFFFFF,
      ));
      final bkp = await backupEngine.createBackup(
        customBackupDir: backupDir, customDocumentsDir: docsDir,
      );
      expect(bkp.success, isTrue);

      // Simulate subsequent local edit that inserts a pending outbox mutation BEFORE restore
      await notesRepo.insertNote(Note(
        id: 'n_unsynced_after_bkp', userId: userId, title: 'Unsynced Edit', content: 'Delete me',
        tags: const [], attachments: const [],
        createdAt: DateTime.utc(2026, 1, 2), updatedAt: DateTime.utc(2026, 1, 2), colorValue: 0xFFFFFFFF,
      ));

      final res = await restoreEngine.restoreFromBackup(
        backupFilePath: bkp.filePath!, customDocumentsDir: docsDir,
      );
      expect(res.success, isTrue);

      final db = await dbService.database;
      final outboxRows = await db.query('sync_outbox', where: 'userId = ?', whereArgs: [userId]);
      expect(outboxRows, isEmpty,
          reason: 'M8-B: stale pre-restore sync_outbox mutations for active user are cleared in restore transaction');
    });
  });

  group('C. Google Drive Authorization Lifecycle Tests (Mocked GoogleSignIn + Loopback HTTP)', () {
    test('C1. Case 1 — Signed out: upload & list fail with unauthenticated and make 0 HTTP calls', () async {
      await sessionManager.clearSession();
      final fakeGoogle = StatefulFakeGoogleSignIn(activeAccount: null);
      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle, httpClient: httpClient, sessionManager: sessionManager,
      );

      final file = File(p.join(testWorkDir.path, 'dummy.qnb'))..writeAsBytesSync([1, 2, 3]);
      final manifest = BackupManifest(
        backupId: 'bkp_auth1', createdAt: DateTime.now().toUtc(),
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h'),
        contents: BackupContentCounts(folders: 0, notes: 0, tasks: 0, attachments: 0),
        checksums: {'manifest': 'c'},
      );

      await expectLater(
        driveService.uploadBackup(localBackupFile: file, manifest: manifest),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.unauthenticated)),
      );
      await expectLater(
        driveService.listBackups(),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.unauthenticated)),
      );
      expect(httpClient.openUrlCount, equals(0));
    });

    test('C2. Case 2 — Identity signed in ONLY: identityScopes excludes Drive; authorizationForScopes=null blocks background/no-prompt Drive calls', () async {
      await setupGoogleUser();
      expect(AuthenticationService.identityScopes, equals(['email', 'profile']));
      final fakeGoogle = StatefulFakeGoogleSignIn(
        activeAccount: FakeGoogleAccount(),
        grantedDriveScope: false,
      );
      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle, httpClient: httpClient, sessionManager: sessionManager,
        promptUserForScope: false,
      );

      expect(await driveService.isDriveAuthorized(), isFalse);
      final file = File(p.join(testWorkDir.path, 'dummy2.qnb'))..writeAsBytesSync([1, 2, 3]);
      final manifest = BackupManifest(
        backupId: 'bkp_auth2', createdAt: DateTime.now().toUtc(),
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h'),
        contents: BackupContentCounts(folders: 0, notes: 0, tasks: 0, attachments: 0),
        checksums: {'manifest': 'c'},
      );

      await expectLater(
        driveService.uploadBackup(localBackupFile: file, manifest: manifest),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.permissionDenied)),
      );
      expect(fakeGoogle.authorizeScopesCount, equals(0));
      expect(httpClient.openUrlCount, equals(0));
    });

    test('C3. Case 3 — Drive permission granted on-demand using drive.file scope allows upload', () async {
      await setupGoogleUser();
      final fakeGoogle = StatefulFakeGoogleSignIn(
        activeAccount: FakeGoogleAccount(),
        grantedDriveScope: false,
        authorizeScopesShouldGrant: true,
      );
      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle, httpClient: httpClient, sessionManager: sessionManager,
      );

      final file = File(p.join(testWorkDir.path, 'dummy3.qnb'))..writeAsBytesSync([1, 2, 3]);
      final manifest = BackupManifest(
        backupId: 'bkp_auth3', createdAt: DateTime.utc(2026, 6, 1),
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h'),
        contents: BackupContentCounts(folders: 0, notes: 0, tasks: 0, attachments: 0),
        checksums: {'manifest': 'c'},
      );

      final meta = await driveService.uploadBackup(localBackupFile: file, manifest: manifest);
      expect(meta.remoteFileId, isNotEmpty);
      expect(fakeGoogle.requestedScopeHistory,
          equals(['https://www.googleapis.com/auth/drive.file']));
      expect(driveServer.requests.last.authorization, equals('Bearer ya29.valid_qa_token'));
    });

    test('C4. Case 4 — Drive permission denied gracefully fails and allows recovery when later granted', () async {
      final userId = await setupGoogleUser();
      await notesRepo.insertNote(Note(
        id: 'n_safe_c4', userId: userId, title: 'Safe', content: 'Data',
        tags: const [], attachments: const [],
        createdAt: DateTime.utc(2026, 6, 1), updatedAt: DateTime.utc(2026, 6, 1), colorValue: 0,
      ));

      final fakeGoogle = StatefulFakeGoogleSignIn(
        activeAccount: FakeGoogleAccount(),
        grantedDriveScope: false,
        authorizeScopesShouldGrant: false,
      );
      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle, httpClient: httpClient, sessionManager: sessionManager,
      );
      final controller = BackupRestoreController(
        backupEngine: backupEngine, restoreEngine: restoreEngine, storageAdapter: driveService,
        sessionManager: sessionManager, autoBackupScheduler: NoOpAutoBackupScheduler(),
      );

      final localRes = await controller.createLocalBackup(
        customBackupDir: backupDir, customDocumentsDir: docsDir,
      );
      expect(localRes?.success, isTrue);

      final failedMeta = await controller.uploadCloudBackup();
      expect(failedMeta, isNull);
      expect(controller.errorMessage, contains('permission to access Google Drive'));
      expect(httpClient.openUrlCount, equals(0));

      // Local data remains intact and user recovers once permission is granted
      expect((await notesRepo.getNotes()).length, equals(1));
      fakeGoogle.authorizeScopesShouldGrant = true;
      final recoveredMeta = await controller.uploadCloudBackup();
      expect(recoveredMeta, isNotNull);
      expect(controller.errorMessage, isNull);
    });

    test('C5a. Case 5 — Revoked/403 non-interactive throws permissionDenied/unauthenticated without false success', () async {
      await setupGoogleUser();
      final fakeGoogle = StatefulFakeGoogleSignIn(
        activeAccount: FakeGoogleAccount(),
        grantedDriveScope: true,
      );
      driveServer.rejectAsInsufficientScope403 = true;
      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle, httpClient: httpClient, sessionManager: sessionManager,
        promptUserForScope: false,
      );

      await expectLater(
        driveService.listBackups(),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.permissionDenied)),
      );
      expect(fakeGoogle.authorizeScopesCount, equals(0));
    });

    test('C5b [P1-C FIXED]. authorizationForScopes PlatformException stops before network AND 401 clears auth token before bounded retry', () async {
      await setupGoogleUser();
      final account = FakeGoogleAccount();
      final fakeGoogle = StatefulFakeGoogleSignIn(
        activeAccount: account,
        grantedDriveScope: false,
      )..throwOnAuthorizationCheck = PlatformException(code: 'status_check_failed');
      driveServer.rejectTokensAs401 = true;

      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle, httpClient: httpClient, sessionManager: sessionManager,
      );

      // 1. authorizationForScopes PlatformException fails BEFORE touching network!
      await expectLater(
        driveService.listBackups(),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.unauthenticated)),
      );
      expect(httpClient.openUrlCount, equals(0));

      // 2. When authorizationForScopes succeeds but server returns 401, clears auth token before 1 bounded retry
      fakeGoogle.throwOnAuthorizationCheck = null;
      fakeGoogle.grantedDriveScope = true;
      await expectLater(
        driveService.listBackups(),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.unauthenticated)),
      );
      expect(account.clearAuthCacheCalls, equals(1));
      expect(httpClient.openUrlCount, equals(2));
    });

    test('C6. Case 6 — Existing Google session with valid scope proceeds without authenticate() or authorizeScopes()', () async {
      await setupGoogleUser();
      final fakeGoogle = StatefulFakeGoogleSignIn(
        activeAccount: FakeGoogleAccount(),
        grantedDriveScope: true,
      );
      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle, httpClient: httpClient, sessionManager: sessionManager,
      );

      final list = await driveService.listBackups();
      expect(list, isEmpty);
      expect(fakeGoogle.authenticateCount, equals(0));
      expect(fakeGoogle.authorizeScopesCount, equals(0));
    });
  });

  group('D. Drive Upload, Discovery, Integrity & Repeated Backups', () {
    test('D1. Upload validates folder hierarchy (Quick Notes -> Backups), filename, mimeType & appProperties', () async {
      await setupGoogleUser();
      final fakeGoogle = StatefulFakeGoogleSignIn(activeAccount: FakeGoogleAccount());
      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle, httpClient: httpClient, sessionManager: sessionManager,
      );

      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir, customDocumentsDir: docsDir,
      );
      final meta = await driveService.uploadBackup(
        localBackupFile: File(bkpRes.filePath!),
        manifest: bkpRes.validationResult!.manifest!,
      );

      final rootFolder = driveServer.entries.values.firstWhere((e) => e.name == 'Quick Notes');
      expect(rootFolder.parents, equals(['root']));
      expect(rootFolder.isFolder, isTrue);

      final backupsFolder = driveServer.entries.values.firstWhere((e) => e.name == 'Backups');
      expect(backupsFolder.parents, equals([rootFolder.id]));
      expect(backupsFolder.isFolder, isTrue);

      final storedFile = driveServer.entries[meta.remoteFileId]!;
      expect(storedFile.parents, equals([backupsFolder.id]));
      expect(storedFile.mimeType, equals('application/octet-stream'));
      expect(storedFile.name, endsWith('.qnb'));
      expect(storedFile.appProperties['sha256Checksum'],
          equals(BackupIntegrity.sha256Bytes(File(bkpRes.filePath!).readAsBytesSync())));
    });

    test('D2 & D3 [P1-A & P1-B FIXED]. Read-only listBackups creates 0 folders AND rejects empty/missing providerUserIdHash', () async {
      await setupGoogleUser(providerUserId: 'google_sub_user_a');
      final fakeGoogle = StatefulFakeGoogleSignIn(activeAccount: FakeGoogleAccount());
      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle, httpClient: httpClient, sessionManager: sessionManager,
      );

      // P1-A Fixed: Calling listBackups() on an empty Drive performs ZERO POST folder creations!
      final initialList = await driveService.listBackups();
      expect(initialList, isEmpty);
      expect(driveServer.requests.where((r) => r.method == 'POST').length, equals(0));

      // Create Quick Notes/Backups folders via upload (genuine destination-needing operation)
      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir, customDocumentsDir: docsDir,
      );
      final uploaded = await driveService.uploadBackup(
        localBackupFile: File(bkpRes.filePath!),
        manifest: bkpRes.validationResult!.manifest!,
      );
      final backupsFolder = driveServer.entries.values.firstWhere((e) => e.name == 'Backups');

      // Seed another user's backup AND an untagged backup (missing providerUserIdHash)
      driveServer.seedRawFile(
        id: 'other_user_file',
        name: 'quick_notes_backup_20260101_000000.qnb',
        parentId: backupsFolder.id,
        bytes: [1, 2, 3],
        appProperties: {
          'backupId': 'bkp_other',
          'providerUserIdHash': BackupIntegrity.sha256String('google_sub_user_b'),
        },
      );
      driveServer.seedRawFile(
        id: 'missing_hash_file',
        name: 'quick_notes_backup_20260102_000000.qnb',
        parentId: backupsFolder.id,
        bytes: [4, 5, 6],
        appProperties: {
          'backupId': 'bkp_untagged',
          // providerUserIdHash omitted!
        },
      );

      final listed = await driveService.listBackups();
      expect(listed.any((b) => b.remoteFileId == uploaded.remoteFileId), isTrue);
      expect(listed.any((b) => b.remoteFileId == 'other_user_file'), isFalse);
      // P1-B Fixed: file lacking providerUserIdHash is REJECTED fail-closed!
      expect(listed.any((b) => b.remoteFileId == 'missing_hash_file'), isFalse);
    });

    test('D4 [P0-5 FIXED]. Download fails closed when metadata GET fails (HTTP 500) and preserves empty destination', () async {
      await setupGoogleUser();
      final fakeGoogle = StatefulFakeGoogleSignIn(activeAccount: FakeGoogleAccount());
      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle, httpClient: httpClient, sessionManager: sessionManager,
      );

      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir, customDocumentsDir: docsDir,
      );
      final meta = await driveService.uploadBackup(
        localBackupFile: File(bkpRes.filePath!),
        manifest: bkpRes.validationResult!.manifest!,
      );

      // When metadata GET succeeds, corrupted media throws downloadFailed:
      driveServer.corruptNextMediaDownload = true;
      await expectLater(
        driveService.downloadBackup(
          remoteFileId: meta.remoteFileId,
          destinationLocalFile: File(p.join(testWorkDir.path, 'corrupt1.qnb')),
        ),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.downloadFailed)),
      );

      // P0-5 Fix: when metadata GET fails (HTTP 500), downloadBackup MUST fail closed and NEVER promote bytes!
      driveServer.failMetadataGetWith500 = true;
      driveServer.corruptNextMediaDownload = true;
      final outCorrupted = File(p.join(testWorkDir.path, 'corrupt_silent.qnb'));
      await expectLater(
        driveService.downloadBackup(
          remoteFileId: meta.remoteFileId,
          destinationLocalFile: outCorrupted,
        ),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.downloadFailed)),
      );
      driveServer.failMetadataGetWith500 = false;
      driveServer.corruptNextMediaDownload = false;
      expect(outCorrupted.existsSync(), isFalse);
      expect(File('${outCorrupted.path}.tmp').existsSync(), isFalse);
    });

    test('D5 & D6 [M8-A FIXED]. Repeated backups preserve DB, keep manual backups intact, retain max 5 auto backups, and prevent same-second local collision', () async {
      final userId = await setupGoogleUser();
      await notesRepo.insertNote(Note(
        id: 'n_rep', userId: userId, title: 'Persist', content: 'Unchanged',
        tags: const [], attachments: const [],
        createdAt: DateTime.utc(2026, 6, 1), updatedAt: DateTime.utc(2026, 6, 1), colorValue: 0,
      ));
      final fakeGoogle = StatefulFakeGoogleSignIn(activeAccount: FakeGoogleAccount());
      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle, httpClient: httpClient, sessionManager: sessionManager,
      );

      // Same-second collision test for local backup creation
      final b1 = await backupEngine.createBackup(customBackupDir: backupDir, customDocumentsDir: docsDir);
      final b2 = await backupEngine.createBackup(customBackupDir: backupDir, customDocumentsDir: docsDir);
      expect(b1.success && b2.success, isTrue);
      expect(b1.filePath, isNot(equals(b2.filePath)));
      expect(File(b1.filePath!).existsSync() && File(b2.filePath!).existsSync(), isTrue);

      // Upload 2 manual backups
      final m1 = await driveService.uploadBackup(
        localBackupFile: File(b1.filePath!), manifest: b1.validationResult!.manifest!, backupType: 'manual',
      );
      final m2 = await driveService.uploadBackup(
        localBackupFile: File(b2.filePath!), manifest: b2.validationResult!.manifest!, backupType: 'manual',
      );

      // Run 7 automatic coordinator backups
      final settingsRepo = AutoBackupSettingsRepository();
      await settingsRepo.updateFrequency(userId, AutoBackupFrequency.daily);
      final coordinator = AutoBackupCoordinator(
        settingsRepository: settingsRepo,
        sessionManager: sessionManager,
        backupEngine: backupEngine,
        storageAdapter: driveService,
        googleSignIn: fakeGoogle,
        documentsDirectoryProvider: () async => docsDir,
        googleAuthVerifier: () async => true,
      );

      for (var i = 0; i < 7; i++) {
        final r = await coordinator.runBackupNow();
        expect(r.isSuccess, isTrue);
      }

      // DB records strictly unchanged & zero duplicates
      final snap = await dbService.getBackupSnapshot(userId);
      expect(snap.notes.length, equals(1));
      expect(snap.notes.first.title, equals('Persist'));

      // Cloud has 2 manual + max 5 automatic = 7 total
      final remoteList = await driveService.listBackups();
      final manualIds = remoteList.where((b) => !b.isAutomatic).map((b) => b.remoteFileId).toSet();
      final autoList = remoteList.where((b) => b.isAutomatic).toList();
      expect(manualIds, containsAll([m1.remoteFileId, m2.remoteFileId]));
      expect(autoList.length, equals(BackupRetentionManager.defaultMaxGoogleDriveBackups));
    });
  });

  group('E. Atomicity, Rollback, Network Failures & Local-First Safety', () {
    test('E1. Malformed/corrupt/unsafe/tampered archives leave existing database & attachments 100% untouched', () async {
      final userId = await setupGoogleUser();
      await notesRepo.insertNote(Note(
        id: 'n_existing', userId: userId, title: 'Valid Note', content: 'Must remain intact',
        tags: const ['safe'], attachments: const [],
        createdAt: DateTime.utc(2026, 6, 1), updatedAt: DateTime.utc(2026, 6, 1), colorValue: 0xFFFFFFFF,
      ));
      final goodBkp = await backupEngine.createBackup(
        customBackupDir: backupDir, customDocumentsDir: docsDir,
      );
      final goodInput = BackupArchiveInput.fromZipBytes(File(goodBkp.filePath!).readAsBytesSync());

      File writeZip(String name, Map<String, List<int>> entries) {
        final zipBytes = ZipEncoder.encode(
          entries.entries.map((e) => ZipInputEntry(name: e.key, bytes: e.value)).toList(),
        );
        return File(p.join(testWorkDir.path, name))..writeAsBytesSync(zipBytes);
      }

      // 1. Corrupted non-ZIP bytes
      final corruptFile = File(p.join(testWorkDir.path, 'corrupt.qnb'))..writeAsStringSync('NOT_A_ZIP');
      expect((await restoreEngine.restoreFromBackup(backupFilePath: corruptFile.path, customDocumentsDir: docsDir)).success, isFalse);

      // 2. Missing manifest
      final noManifestEntries = Map<String, List<int>>.from(goodInput.entries)..remove(BackupFormat.manifestFileName);
      final noManifestFile = writeZip('no_manifest.qnb', noManifestEntries);
      expect((await restoreEngine.restoreFromBackup(backupFilePath: noManifestFile.path, customDocumentsDir: docsDir)).success, isFalse);

      // 3. Invalid checksum (notes tampered without updating manifest)
      final tamperedEntries = Map<String, List<int>>.from(goodInput.entries);
      tamperedEntries[BackupFormat.notesDataFileName] = utf8.encode('[]');
      final tamperedFile = writeZip('tampered_notes.qnb', tamperedEntries);
      expect((await restoreEngine.restoreFromBackup(backupFilePath: tamperedFile.path, customDocumentsDir: docsDir)).success, isFalse);

      // 4. Dangerous extension (.apk)
      final apkEntries = Map<String, List<int>>.from(goodInput.entries)
        ..['attachments/evil.apk'] = [1, 2, 3];
      final apkFile = writeZip('evil_apk.qnb', apkEntries);
      expect((await restoreEngine.restoreFromBackup(backupFilePath: apkFile.path, customDocumentsDir: docsDir)).success, isFalse);

      // 5. Path traversal
      final travEntries = Map<String, List<int>>.from(goodInput.entries)
        ..['../escape.txt'] = [1, 2, 3];
      final travFile = writeZip('traversal.qnb', travEntries);
      expect((await restoreEngine.restoreFromBackup(backupFilePath: travFile.path, customDocumentsDir: docsDir)).success, isFalse);

      // Verify existing data is 100% preserved
      final remaining = await notesRepo.getNotes();
      expect(remaining.length, equals(1));
      expect(remaining.first.id, equals('n_existing'));
      expect(remaining.first.title, equals('Valid Note'));
    });

    test('E2 [C7 FIXED]. Pre-restore safety snapshot uses automatic mode so dangling local image never blocks healthy restore', () async {
      final userId = await setupGoogleUser();
      // Create valid backup while DB is healthy
      await notesRepo.insertNote(Note(
        id: 'n_good', userId: userId, title: 'Healthy Note', content: 'Good',
        tags: const [], attachments: const [],
        createdAt: DateTime.utc(2026, 6, 1), updatedAt: DateTime.utc(2026, 6, 1), colorValue: 0xFFFFFFFF,
      ));
      final goodBkp = await backupEngine.createBackup(
        customBackupDir: backupDir, customDocumentsDir: docsDir,
      );
      expect(goodBkp.success, isTrue);

      // Now local state has a broken/deleted image reference (common real-world state from external cache picker)
      await notesRepo.insertNote(Note(
        id: 'n_broken_local', userId: userId, title: 'Cache Image Gone',
        content: '![lost](file:///data/user/0/cache/deleted.jpg)',
        tags: const [], attachments: const [{'id': 'a', 'path': 'file:///data/user/0/cache/deleted.jpg'}],
        createdAt: DateTime.utc(2026, 6, 2), updatedAt: DateTime.utc(2026, 6, 2), colorValue: 0xFFFFFFFF,
      ));

      // Manual backup still fails fast on broken local asset
      final manualCheck = await backupEngine.createBackup(
        customBackupDir: backupDir, customDocumentsDir: docsDir,
      );
      expect(manualCheck.success, isFalse);

      // Healthy restore succeeds by taking pre-restore safety snapshot in BackupMode.automatic
      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: goodBkp.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue);
      final restored = await notesRepo.getNotes();
      expect(restored.map((n) => n.id), equals(['n_good']));
    });

    test('E3. Network failures, 429/503 retry recovery, empty upload fileId, 404, and local-first safety', () async {
      final userId = await setupGoogleUser();
      await notesRepo.insertNote(Note(
        id: 'n_local_first', userId: userId, title: 'Local First Protected', content: 'Safe',
        tags: const [], attachments: const [],
        createdAt: DateTime.utc(2026, 6, 1), updatedAt: DateTime.utc(2026, 6, 1), colorValue: 0xFFFFFFFF,
      ));
      final bkp = await backupEngine.createBackup(
        customBackupDir: backupDir, customDocumentsDir: docsDir,
      );
      final manifest = bkp.validationResult!.manifest!;
      final fakeGoogle = StatefulFakeGoogleSignIn(activeAccount: FakeGoogleAccount());
      final httpClient = LoopbackRoutingHttpClient(driveServer.port);
      final driveService = GoogleDriveBackupService(
        googleSignIn: fakeGoogle, httpClient: httpClient, sessionManager: sessionManager,
      );

      // 1a. Transient socket drop recovers automatically via retry
      httpClient.throwSocketErrorOnNextOpen = true;
      expect(await driveService.listBackups(), isEmpty);

      // 1b. Persistent socket unavailable exhausts retries and throws networkUnavailable
      httpClient.alwaysThrowSocketError = true;
      await expectLater(
        driveService.listBackups(),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.networkUnavailable)),
      );
      httpClient.alwaysThrowSocketError = false;

      // 2. Empty file ID on upload response throws uploadFailed (never false success)
      driveServer.returnEmptyIdOnUpload = true;
      await expectLater(
        driveService.uploadBackup(localBackupFile: File(bkp.filePath!), manifest: manifest),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.uploadFailed)),
      );
      driveServer.returnEmptyIdOnUpload = false;

      // 3. Transient 503 then recovery within retry budget
      driveServer.queuedHttpErrorCodes.add(503);
      final metaAfterRetry = await driveService.uploadBackup(
        localBackupFile: File(bkp.filePath!), manifest: manifest,
      );
      expect(metaAfterRetry.remoteFileId, isNotEmpty);

      // 4. 404 on missing file
      await expectLater(
        driveService.downloadBackup(
          remoteFileId: 'non_existent_id',
          destinationLocalFile: File(p.join(testWorkDir.path, 'missing.qnb')),
        ),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.backupNotFound)),
      );

      // 5. Signing out preserves local SQLite notes for same userId
      await sessionManager.clearSession();
      final db = await dbService.database;
      final rows = await db.query('notes', where: 'userId = ?', whereArgs: [userId]);
      expect(rows.length, equals(1));
      expect(rows.first['title'], equals('Local First Protected'));
    });

    test('E4 [M8-C FIXED]. Mid-transaction SQLite failure rolls back DB, restores preserved attachments, AND removes newly staged Stage 2 files', () async {
      final userId = await setupGoogleUser();
      final imagesDir = Directory(p.join(docsDir.path, 'images'))..createSync(recursive: true);
      final stagedImgFile = File(p.join(imagesDir.path, 'staged_new_img.png'))
        ..writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 10, 20, 30]);

      await notesRepo.insertNote(Note(
        id: 'n_target_tx_fail',
        userId: userId,
        title: 'Target Backup Note',
        content: '![new](file://${stagedImgFile.path})',
        tags: const [],
        attachments: [
          {'id': 'a_new', 'path': 'file://${stagedImgFile.path}'}
        ],
        createdAt: DateTime.utc(2026, 6, 1),
        updatedAt: DateTime.utc(2026, 6, 1),
        colorValue: 0xFFFFFFFF,
      ));
      final backupToRestore = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(backupToRestore.success, isTrue);

      // Replace local state with "before restore" data + remove staged_new_img.png
      final db = await dbService.database;
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);
      stagedImgFile.deleteSync();
      final existingImgFile = File(p.join(imagesDir.path, 'existing_img.png'))
        ..writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);
      await notesRepo.insertNote(Note(
        id: 'n_valid_before',
        userId: userId,
        title: 'Valid Pre-Restore Note',
        content: '![old](file://${existingImgFile.path})',
        tags: const [],
        attachments: [
          {'id': 'a_old', 'path': 'file://${existingImgFile.path}'}
        ],
        createdAt: DateTime.utc(2026, 6, 2),
        updatedAt: DateTime.utc(2026, 6, 2),
        colorValue: 0xFFFFFFFF,
      ));

      // Overwrite existing_img in target backup only? No, delete existingImgFile? Wait: keep existingImgFile on disk!
      // Inject SQLite abort trigger during Stage 3 commit transaction after deleting n_valid_before!
      await db.execute('''
        CREATE TRIGGER qa_abort_restore_insert
        BEFORE INSERT ON notes
        WHEN NEW.id = 'n_target_tx_fail'
        BEGIN
          SELECT RAISE(ABORT, 'Simulated mid-transaction disk full');
        END;
      ''');

      try {
        final restoreRes = await restoreEngine.restoreFromBackup(
          backupFilePath: backupToRestore.filePath!,
          customDocumentsDir: docsDir,
        );
        expect(restoreRes.success, isFalse);
        expect(restoreRes.error?.type, equals(RestoreErrorType.databaseRestoreFailed));
      } finally {
        await db.execute('DROP TRIGGER IF EXISTS qa_abort_restore_insert');
      }

      // Database atomicity PASSES: SQLite transaction rollback preserves pre-restore note!
      final postFailureNotes = await notesRepo.getNotes();
      expect(postFailureNotes.length, equals(1));
      expect(postFailureNotes.first.id, equals('n_valid_before'));
      expect(postFailureNotes.first.title, equals('Valid Pre-Restore Note'));

      // Existing attachment file on disk is preserved:
      expect(existingImgFile.existsSync(), isTrue);

      // M8-C fixed: newly staged attachment from Stage 2 IS cleaned up on DB rollback!
      expect(File(p.join(imagesDir.path, 'staged_new_img.png')).existsSync(), isFalse,
          reason: 'M8-C: Stage 2 newly created attachment files must be removed during restore rollback');
      expect(File(p.join(docsDir.path, 'staged_new_img.png')).existsSync(), isFalse);
    });
  });

  group('F. Security / Privacy, False-Positive Checks & Vault Interaction', () {
    test('F1. .qnb archive never contains OAuth tokens, vault secrets, outbox items, or notificationIds', () async {
      final userId = await setupGoogleUser(
        accessToken: 'SENSITIVE_OAUTH_ACCESS_TOKEN_XYZ',
        idToken: 'SENSITIVE_JWT_ID_TOKEN_ABC',
      );
      await VaultService.instance.setVaultPin('9876');
      final encryptedNoteBody = await VaultService.instance.encryptText('Secret vault text');
      final vaultKey = secureStorageStore['vault_master_key']!;

      await tasksRepo.insertTask(TaskItem(
        id: 't_sec', userId: userId, title: 'Sec Task',
        dueDate: DateTime.utc(2026, 6, 1), priority: 'High', notificationId: 918273,
      ));
      await notesRepo.insertNote(Note(
        id: 'n_vault', userId: userId, title: 'Vault', content: encryptedNoteBody,
        tags: const [], attachments: const [], isLocked: true,
        createdAt: DateTime.utc(2026, 6, 1), updatedAt: DateTime.utc(2026, 6, 1), colorValue: 0xFFFFFFFF,
      ));

      final bkp = await backupEngine.createBackup(
        customBackupDir: backupDir, customDocumentsDir: docsDir,
      );
      expect(bkp.success, isTrue);

      final zipEntries = ZipDecoder.decode(File(bkp.filePath!).readAsBytesSync());
      final combinedText = zipEntries
          .where((e) => !e.name.startsWith('attachments/'))
          .map((e) => '${e.name}:${utf8.decode(e.data)}')
          .join('\n');

      expect(combinedText, isNot(contains('SENSITIVE_OAUTH_ACCESS_TOKEN_XYZ')));
      expect(combinedText, isNot(contains('SENSITIVE_JWT_ID_TOKEN_ABC')));
      expect(combinedText, isNot(contains(vaultKey)));
      expect(combinedText, isNot(contains('9876')));
      expect(combinedText, isNot(contains('sync_outbox')));
      expect(combinedText, isNot(contains('918273')));
      expect(combinedText, isNot(contains('notificationId')));

      // Also verify DriveStorageException & AutoBackupConfig sanitization
      final err = AutoBackupConfig.sanitizeFailureReason(
        'Exception: Bearer SENSITIVE_OAUTH_ACCESS_TOKEN_XYZ at /data/user/0/secret/file.qnb',
      );
      expect(err, isNot(contains('SENSITIVE_OAUTH_ACCESS_TOKEN_XYZ')));
      expect(err, isNot(contains('/data/user/0')));
    });

    test('F2 [C6 FIXED]. Vault-locked notes preserve encryption boundary while backup & restore detect locked content and emit explicit warnings', () async {
      final userId = await setupGoogleUser();
      final imagesDir = Directory(p.join(docsDir.path, 'images'))..createSync(recursive: true);
      final secretImg = File(p.join(imagesDir.path, 'vault_secret.png'))
        ..writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 9, 8, 7]);

      final plainSecret = 'Top secret!\n![hidden](file://${secretImg.path})';
      await VaultService.instance.setVaultPin('2468');
      final encryptedContent = await VaultService.instance.encryptText(plainSecret);

      await notesRepo.insertNote(Note(
        id: 'n_locked_fidelity', userId: userId, title: 'EncryptedTitle',
        content: encryptedContent, tags: const [], attachments: const [], isLocked: true,
        createdAt: DateTime.utc(2026, 6, 1), updatedAt: DateTime.utc(2026, 6, 1), colorValue: 0xFFFFFFFF,
      ));

      final bkp = await backupEngine.createBackup(
        customBackupDir: backupDir, customDocumentsDir: docsDir,
      );
      expect(bkp.success, isTrue);
      expect(bkp.lockedNoteCount, equals(1));
      expect(bkp.warnings, isNotEmpty);
      expect(bkp.warnings.first, contains('vault-locked'));
      expect(bkp.warnings.first, contains('inline images'));
      // Security boundary intact: ciphertext not decrypted into backup & raw inline image not extracted
      expect(bkp.attachmentCount, equals(0));

      // Simulate new device / reinstall: clear secure storage (`vault_master_key`)
      secureStorageStore.clear();
      final res = await restoreEngine.restoreFromBackup(
        backupFilePath: bkp.filePath!, customDocumentsDir: docsDir,
      );
      expect(res.success, isTrue);
      expect(res.lockedNoteCount, equals(1));
      expect(res.unrecoverableLockedNoteCount, equals(1));
      expect(res.hasUnrecoverableLockedNotes, isTrue);
      expect(res.warnings.join(' '), contains('Vault master key'));
      expect(await VaultService.instance.hasMasterKey(), isFalse);

      final restored = await notesRepo.getNoteById('n_locked_fidelity');
      expect(restored?.content, equals(encryptedContent));
      final decryptedOnNewDevice = await VaultService.instance.decryptText(restored!.content);
      expect(decryptedOnNewDevice, equals(encryptedContent));
      expect(decryptedOnNewDevice, isNot(equals(plainSecret)));
    });

    test('F3 [P1-D FIXED]. BackupRestoreController.fetchCurrentDataCounts() returns accurate non-deleted counts scoped to active user', () async {
      final userId = await setupGoogleUser();
      await foldersRepo.insertFolder(Folder(
        id: 'f_cnt', userId: userId, name: 'Folder 1', createdAt: DateTime.utc(2026, 6, 1),
      ));
      await notesRepo.insertNote(Note(
        id: 'n_cnt', userId: userId, title: 'Note 1', content: 'Body',
        tags: const [], attachments: const [],
        createdAt: DateTime.utc(2026, 6, 1), updatedAt: DateTime.utc(2026, 6, 1), colorValue: 0xFFFFFFFF,
      ));
      await tasksRepo.insertTask(TaskItem(
        id: 't_cnt', userId: userId, title: 'Task 1',
        dueDate: DateTime.utc(2026, 6, 1), priority: 'Medium',
      ));

      final controller = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: GoogleDriveBackupService(
          googleSignIn: StatefulFakeGoogleSignIn(activeAccount: FakeGoogleAccount()),
          httpClient: LoopbackRoutingHttpClient(driveServer.port),
          sessionManager: sessionManager,
        ),
        sessionManager: sessionManager,
        autoBackupScheduler: NoOpAutoBackupScheduler(),
      );

      final counts = await controller.fetchCurrentDataCounts();
      expect(counts, equals({'notes': 1, 'folders': 1, 'tasks': 1, 'attachments': 0}),
          reason: 'P1-D fixed: queries userId and isDeleted columns accurately');
    });

    test('F4 [P1-E FIXED]. BackupRestoreController.uploadCloudBackup() always captures a fresh snapshot instead of stale cached local backup', () async {
      final userId = await setupGoogleUser();
      await notesRepo.insertNote(Note(
        id: 'n_stale_1', userId: userId, title: 'First', content: '1',
        tags: const [], attachments: const [],
        createdAt: DateTime.utc(2026, 6, 1), updatedAt: DateTime.utc(2026, 6, 1), colorValue: 0xFFFFFFFF,
      ));

      final driveService = GoogleDriveBackupService(
        googleSignIn: StatefulFakeGoogleSignIn(activeAccount: FakeGoogleAccount()),
        httpClient: LoopbackRoutingHttpClient(driveServer.port),
        sessionManager: sessionManager,
      );
      final controller = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: driveService,
        sessionManager: sessionManager,
        autoBackupScheduler: NoOpAutoBackupScheduler(),
      );

      await controller.createLocalBackup(
        customBackupDir: backupDir, customDocumentsDir: docsDir,
      );
      // User subsequently adds Note #2 and taps "Back Up to Drive" without re-running "Create Local Backup"
      await notesRepo.insertNote(Note(
        id: 'n_stale_2', userId: userId, title: 'Second (fresh!)', content: '2',
        tags: const [], attachments: const [],
        createdAt: DateTime.utc(2026, 6, 2), updatedAt: DateTime.utc(2026, 6, 2), colorValue: 0xFFFFFFFF,
      ));

      final uploaded = await controller.uploadCloudBackup();
      expect(uploaded, isNotNull);
      expect(uploaded!.noteCount, equals(2),
          reason: 'P1-E fixed: uploadCloudBackup generates fresh live snapshot including Note #2');
      final dl = File(p.join(testWorkDir.path, 'f4_fresh.qnb'));
      await driveService.downloadBackup(
        remoteFileId: uploaded.remoteFileId,
        destinationLocalFile: dl,
      );
      final dlInput = BackupArchiveInput.fromZipBytes(dl.readAsBytesSync());
      final notesJson = dlInput.getFileString(BackupFormat.notesDataFileName)!;
      expect(notesJson, contains('Second (fresh!)'));
    });
  });

  group('G. Expanded Triage Verification Matrix (Real-Device Cache Path, Exact C2/C3/C5 Matrices & Medium Checks)', () {
    test('G1 [P0-1 VERIFIED FIXED]. Legacy Android cache path outside docsDir succeeds in BackupEngine AND unblocks RestoreEngine safety snapshot', () async {
      final userId = await setupGoogleUser();

      // First create a clean valid backup archive to simulate an existing cloud backup we want to restore later
      final validArchiveRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(validArchiveRes.success, isTrue);

      // Simulate a legacy note still referencing Android image_picker cache/1000142439.png directly
      final cacheDir = Directory(p.join(testWorkDir.path, 'cache'))
        ..createSync(recursive: true);
      final cachedImg = File(p.join(cacheDir.path, '1000142439.png'))
        ..writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);

      await notesRepo.insertNote(Note(
        id: 'n_cache_img',
        userId: userId,
        title: 'QA Cache Image Note',
        content: '![Image](file://${cachedImg.path}?width=300)',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.utc(2026, 6, 3),
        updatedAt: DateTime.utc(2026, 6, 3),
        colorValue: 0xFFFFFFFF,
      ));

      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(bkpRes.success, isTrue, reason: bkpRes.error);
      expect(bkpRes.attachmentCount, equals(1));

      // Verify RestoreEngine Gate 4 safety snapshot is no longer blocked by a valid cache attachment reference
      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: validArchiveRes.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue, reason: restoreRes.error?.message);
    });

    test('G2 [P0-3 FIXED — C2 FULL MATRIX]. All 7 whitespace & Unicode filenames succeed round-trip via Uri.file and attachment://', () async {
      final userId = await setupGoogleUser();
      final imagesDir = Directory(p.join(docsDir.path, 'images'))
        ..createSync(recursive: true);

      const spaceNames = ['image 01.jpg', 'my photo.png', 'family photo.jpg'];
      const unicodeNames = [
        'IMG_తెలుగు.jpg',
        'IMG_हिंदी.jpg',
        'IMG_日本語.jpg',
        'IMG_العربية.jpg',
      ];

      for (final name in [...spaceNames, ...unicodeNames]) {
        imagesDir.createSync(recursive: true);
        final originalBytes = [0xFF, 0xD8, 0xFF, 0xE0, ...utf8.encode(name)];
        final f = File(p.join(imagesDir.path, name))
          ..writeAsBytesSync(originalBytes);

        // 1. Uri.file(...) percent-encoded file:// URI round-trips cleanly
        await notesRepo.insertNote(Note(
          id: 'n_uri_${name.hashCode}',
          userId: userId,
          title: 'URI $name',
          content: '![alt](${Uri.file(f.path)})',
          tags: const [],
          attachments: [
            {'id': 'att_${name.hashCode}', 'path': Uri.file(f.path).toString()}
          ],
          createdAt: DateTime.utc(2026, 6, 4),
          updatedAt: DateTime.utc(2026, 6, 4),
          colorValue: 0xFFFFFFFF,
        ));
        final uriRes = await backupEngine.createBackup(
          customBackupDir: backupDir,
          customDocumentsDir: docsDir,
        );
        expect(uriRes.success, isTrue,
            reason: 'Expected file:// success for $name: ${uriRes.error}');
        await notesRepo.deleteNote('n_uri_${name.hashCode}');
        imagesDir.deleteSync(recursive: true);
        final uriRestoreRes = await restoreEngine.restoreFromBackup(
          backupFilePath: uriRes.filePath!,
          customDocumentsDir: docsDir,
        );
        expect(uriRestoreRes.success, isTrue,
            reason: 'Expected restore success for $name: ${uriRestoreRes.error?.message}');
        final restoredFromUri = File(p.join(docsDir.path, 'images', name));
        expect(restoredFromUri.existsSync(), isTrue);
        expect(
          crypto.sha256.convert(restoredFromUri.readAsBytesSync()).toString(),
          equals(crypto.sha256.convert(originalBytes).toString()),
        );
        await notesRepo.deleteNote('n_uri_${name.hashCode}');

        // 2. Direct attachment:// round-trips cleanly through BackupValidator, ZipEncoder/Decoder, and RestoreEngine
        await notesRepo.insertNote(Note(
          id: 'n_att_${name.hashCode}',
          userId: userId,
          title: 'Att $name',
          content: '![alt](attachment://$name)',
          tags: const [],
          attachments: [
            {'id': 'att2_${name.hashCode}', 'path': 'attachment://$name'}
          ],
          createdAt: DateTime.utc(2026, 6, 4),
          updatedAt: DateTime.utc(2026, 6, 4),
          colorValue: 0xFFFFFFFF,
        ));
        final attRes = await backupEngine.createBackup(
          customBackupDir: backupDir,
          customDocumentsDir: docsDir,
        );
        expect(attRes.success, isTrue,
            reason: 'Expected attachment:// success for $name: ${attRes.error}');
        await notesRepo.deleteNote('n_att_${name.hashCode}');
        imagesDir.deleteSync(recursive: true);
        final restoreRes = await restoreEngine.restoreFromBackup(
          backupFilePath: attRes.filePath!,
          customDocumentsDir: docsDir,
        );
        expect(restoreRes.success, isTrue,
            reason: 'Expected attachment:// restore success for $name: ${restoreRes.error?.message}');
        final restoredAttFile = File(p.join(docsDir.path, 'images', name));
        expect(restoredAttFile.existsSync(), isTrue);
        expect(
          crypto.sha256.convert(restoredAttFile.readAsBytesSync()).toString(),
          equals(crypto.sha256.convert(originalBytes).toString()),
        );
        await notesRepo.deleteNote('n_att_${name.hashCode}');
      }
    });

    test('G3 [P0-4 FIXED — C3 EXACT VECTORS]. BackupIntegrity.sha256Bytes matches standard NIST SHA-256 on empty, "abc", binary & real .qnb bytes', () async {
      await setupGoogleUser();
      final qnbRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(qnbRes.success, isTrue);
      final qnbBytes = File(qnbRes.filePath!).readAsBytesSync();

      final vectors = <String, List<int>>{
        'empty': const [],
        'abc': utf8.encode('abc'),
        'binary': [0x00, 0x01, 0x7F, 0x80, 0xFE, 0xFF],
        'real_qnb': qnbBytes,
      };

      for (final entry in vectors.entries) {
        final actual = BackupIntegrity.sha256Bytes(entry.value);
        final nist = crypto.sha256.convert(entry.value).toString();
        expect(actual, equals(nist),
            reason: 'P0-4 standard SHA-256 matches NIST FIPS 180-4 on ${entry.key}');
        expect(BackupIntegrity.legacyPreP04Sha256Bytes(entry.value),
            isNot(equals(nist)),
            reason: 'Legacy pre-P0-4 digest stays isolated for old archives');
      }
    });

    test('G4 [P0-5 FIXED — C5 ALL 6 CASES]. Download checksum enforcement fails closed on 404, 500, missing key, empty, and malformed sha256Checksum', () async {
      final userId = await setupGoogleUser();
      final driveService = GoogleDriveBackupService(
        googleSignIn: StatefulFakeGoogleSignIn(activeAccount: FakeGoogleAccount()),
        httpClient: LoopbackRoutingHttpClient(driveServer.port),
        sessionManager: sessionManager,
      );

      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      final metaValid = await driveService.uploadBackup(
        localBackupFile: File(bkpRes.filePath!),
        manifest: bkpRes.validationResult!.manifest!,
      );
      final backupsFolderId = driveServer.entries.values
          .firstWhere((e) => e.isFolder && e.name == 'Backups')
          .id;

      // Case 1: Correct metadata + uncorrupted bytes -> PASSES
      final out1 = File(p.join(testWorkDir.path, 'c5_case1.qnb'));
      await driveService.downloadBackup(
        remoteFileId: metaValid.remoteFileId,
        destinationLocalFile: out1,
      );
      expect(out1.existsSync(), isTrue);

      // Case 2: Correct metadata + corrupted bytes -> REJECTS with downloadFailed
      driveServer.corruptNextMediaDownload = true;
      final out2 = File(p.join(testWorkDir.path, 'c5_case2.qnb'));
      await expectLater(
        driveService.downloadBackup(
          remoteFileId: metaValid.remoteFileId,
          destinationLocalFile: out2,
        ),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.downloadFailed)),
      );
      expect(out2.existsSync(), isFalse);

      // Case 3: Missing metadata (404 on metadata GET) + corrupted bytes -> FAILS CLOSED
      driveServer.failMetadataGetWith404 = true;
      driveServer.corruptNextMediaDownload = true;
      final out3 = File(p.join(testWorkDir.path, 'c5_case3_404.qnb'));
      await expectLater(
        driveService.downloadBackup(
          remoteFileId: metaValid.remoteFileId,
          destinationLocalFile: out3,
        ),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.backupNotFound)),
      );
      driveServer.failMetadataGetWith404 = false;
      driveServer.corruptNextMediaDownload = false;
      expect(out3.existsSync(), isFalse);

      // Case 4: Metadata GET 500 failure + corrupted bytes -> FAILS CLOSED
      driveServer.failMetadataGetWith500 = true;
      driveServer.corruptNextMediaDownload = true;
      final out4 = File(p.join(testWorkDir.path, 'c5_case4_500.qnb'));
      await expectLater(
        driveService.downloadBackup(
          remoteFileId: metaValid.remoteFileId,
          destinationLocalFile: out4,
        ),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.downloadFailed)),
      );
      driveServer.failMetadataGetWith500 = false;
      driveServer.corruptNextMediaDownload = false;
      expect(out4.existsSync(), isFalse);

      // Case 5a: Empty sha256Checksum + corrupted bytes -> FAILS CLOSED
      driveServer.seedRawFile(
        id: 'drv_empty_sha',
        name: 'empty_sha.qnb',
        parentId: backupsFolderId,
        bytes: File(bkpRes.filePath!).readAsBytesSync(),
        appProperties: {
          'providerUserIdHash': BackupIntegrity.sha256String(userId),
          'sha256Checksum': '',
        },
      );
      driveServer.corruptNextMediaDownload = true;
      final out5a = File(p.join(testWorkDir.path, 'c5_case5_empty.qnb'));
      await expectLater(
        driveService.downloadBackup(
          remoteFileId: 'drv_empty_sha',
          destinationLocalFile: out5a,
        ),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.downloadFailed)),
      );
      driveServer.corruptNextMediaDownload = false;
      expect(out5a.existsSync(), isFalse);

      // Case 5b: Malformed non-empty sha256Checksum -> FAILS CLOSED
      driveServer.seedRawFile(
        id: 'drv_bad_sha',
        name: 'bad_sha.qnb',
        parentId: backupsFolderId,
        bytes: File(bkpRes.filePath!).readAsBytesSync(),
        appProperties: {
          'providerUserIdHash': BackupIntegrity.sha256String(userId),
          'sha256Checksum': 'not_a_sha',
        },
      );
      final out5b = File(p.join(testWorkDir.path, 'c5_case5_malformed.qnb'));
      await expectLater(
        driveService.downloadBackup(
          remoteFileId: 'drv_bad_sha',
          destinationLocalFile: out5b,
        ),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.downloadFailed)),
      );
      expect(out5b.existsSync(), isFalse);

      // Case 6: Missing sha256Checksum key + corrupted bytes -> FAILS CLOSED
      driveServer.seedRawFile(
        id: 'drv_missing_sha',
        name: 'missing_sha.qnb',
        parentId: backupsFolderId,
        bytes: File(bkpRes.filePath!).readAsBytesSync(),
        appProperties: {
          'providerUserIdHash': BackupIntegrity.sha256String(userId),
        },
      );
      driveServer.corruptNextMediaDownload = true;
      final out6 = File(p.join(testWorkDir.path, 'c5_case6_missing.qnb'));
      await expectLater(
        driveService.downloadBackup(
          remoteFileId: 'drv_missing_sha',
          destinationLocalFile: out6,
        ),
        throwsA(isA<DriveStorageException>()
            .having((e) => e.type, 'type', DriveStorageErrorType.downloadFailed)),
      );
      driveServer.corruptNextMediaDownload = false;
      expect(out6.existsSync(), isFalse);
    });

    test('G5 [P1-A FIXED]. listBackups() performs 0 folder POSTs on read AND paginates nextPageToken across all pages', () async {
      final userId = await setupGoogleUser();
      final driveService = GoogleDriveBackupService(
        googleSignIn: StatefulFakeGoogleSignIn(activeAccount: FakeGoogleAccount()),
        httpClient: LoopbackRoutingHttpClient(driveServer.port),
        sessionManager: sessionManager,
      );

      // 1. Calling listBackups() on an empty Drive performs ZERO POST folder creation requests!
      final initialList = await driveService.listBackups();
      expect(initialList, isEmpty);
      expect(
        driveServer.requests.where((r) => r.method == 'POST' && r.path == '/drive/v3/files').length,
        equals(0),
      );

      // 2. Upload creates folders only when writing; seed 3 total backups with listPageSize = 2
      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      final meta1 = await driveService.uploadBackup(
        localBackupFile: File(bkpRes.filePath!),
        manifest: bkpRes.validationResult!.manifest!,
      );
      final backupsFolderId = driveServer.entries.values
          .firstWhere((e) => e.isFolder && e.name == 'Backups')
          .id;

      final bytes = File(bkpRes.filePath!).readAsBytesSync();
      final hash = BackupIntegrity.sha256String('google_sub_qa_001');
      final fallbackHash = BackupIntegrity.sha256String(userId);
      for (var i = 0; i < 2; i++) {
        driveServer.seedRawFile(
          id: 'paged_$i',
          name: 'quick_notes_backup_2026060${i + 1}_000000.qnb',
          parentId: backupsFolderId,
          bytes: bytes,
          appProperties: {
            'hashAlgorithm': BackupFormat.standardHashAlgorithm,
            'providerUserIdHash': hash.isNotEmpty ? hash : fallbackHash,
            'sha256Checksum': BackupIntegrity.sha256Bytes(bytes),
          },
          createdTime: DateTime.utc(2026, 6, 1 + i),
        );
      }

      driveServer.listPageSize = 2;
      final pagedResults = await driveService.listBackups();
      expect(pagedResults.length, equals(3),
          reason: 'P1-A fixed: listBackups() follows nextPageToken through terminal page');
      expect(pagedResults.any((b) => b.remoteFileId == meta1.remoteFileId), isTrue);
    });
  });
}
