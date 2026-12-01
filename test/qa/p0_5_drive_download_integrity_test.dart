import 'dart:async';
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
import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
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

class _StoredFile {
  final String id;
  final String name;
  final String mimeType;
  final List<String> parents;
  final dynamic rawAppProperties;
  final dynamic rawSize;
  final List<int> bytes;
  final DateTime createdTime;

  _StoredFile({
    required this.id,
    required this.name,
    required this.mimeType,
    required this.parents,
    required this.rawAppProperties,
    this.rawSize,
    required this.bytes,
    required this.createdTime,
  });

  bool get isFolder => mimeType == 'application/vnd.google-apps.folder';
}

class _P05LoopbackDriveServer {
  late final HttpServer _server;
  final Map<String, _StoredFile> entries = {};
  int _seq = 1;

  int? forcedMetadataStatusCode;
  String? forcedMetadataRawBody;
  int? forcedMediaStatusCode;
  int? retryAfterSecondsHeader;
  bool corruptNextDownload = false;
  bool omitAppPropertiesKeyOnMetadata = false;
  bool includeSizeInMetadata = true;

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
      rawAppProperties: const <String, String>{},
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
    dynamic rawAppProperties,
    dynamic rawSize,
    DateTime? createdTime,
  }) {
    entries[id] = _StoredFile(
      id: id,
      name: name,
      mimeType: 'application/octet-stream',
      parents: [parentId],
      rawAppProperties: rawAppProperties,
      rawSize: rawSize,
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
        rawAppProperties: Map<String, String>.from(meta['appProperties'] as Map),
        rawSize: parsed.$2.length.toString(),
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
        rawAppProperties: const <String, String>{},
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
          'size': e.rawSize?.toString() ?? e.bytes.length.toString(),
          'createdTime': e.createdTime.toIso8601String(),
          'modifiedTime': e.createdTime.toIso8601String(),
          if (e.rawAppProperties != null) 'appProperties': e.rawAppProperties,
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

      if (req.uri.queryParameters['alt'] == 'media') {
        if (forcedMediaStatusCode != null) {
          final code = forcedMediaStatusCode!;
          req.response.statusCode = code;
          if (code == 206) {
            final partial =
                file == null ? <int>[1, 2, 3] : file.bytes.sublist(0, file.bytes.length ~/ 2);
            req.response.add(partial);
          }
          await req.response.close();
          return;
        }
        if (file == null) {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        final outBytes = List<int>.from(file.bytes);
        if (corruptNextDownload && outBytes.isNotEmpty) {
          corruptNextDownload = false;
          outBytes[0] = outBytes[0] ^ 0x01;
        }
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.binary
          ..contentLength = outBytes.length
          ..add(outBytes);
        await req.response.close();
        return;
      }

      if (forcedMetadataStatusCode != null) {
        req.response.statusCode = forcedMetadataStatusCode!;
        if (retryAfterSecondsHeader != null) {
          req.response.headers.set('retry-after', '$retryAfterSecondsHeader');
        }
        if (forcedMetadataRawBody != null) {
          req.response.write(forcedMetadataRawBody);
        }
        await req.response.close();
        return;
      }

      if (forcedMetadataRawBody != null) {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(forcedMetadataRawBody);
        await req.response.close();
        return;
      }

      if (file == null) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }

      final payload = <String, dynamic>{
        'id': file.id,
        if (includeSizeInMetadata)
          'size': file.rawSize ?? file.bytes.length.toString(),
        if (!omitAppPropertiesKeyOnMetadata && file.rawAppProperties != null)
          'appProperties': file.rawAppProperties,
      };
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(payload));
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

class _P05HttpOverrides extends HttpOverrides {}

class _P05LoopbackHttpClient implements HttpClient {
  final int targetPort;
  final HttpClient _inner = HttpOverrides.runWithHttpOverrides(
    () => HttpClient()..idleTimeout = const Duration(milliseconds: 100),
    _P05HttpOverrides(),
  );
  bool throwSocketOnMetadataGet = false;
  HttpClientResponse Function(Uri url)? customMediaResponse;

  _P05LoopbackHttpClient(this.targetPort);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final isMetadataGet = method == 'GET' &&
        url.path.startsWith('/drive/v3/files/') &&
        url.queryParameters['alt'] != 'media';
    if (throwSocketOnMetadataGet && isMetadataGet) {
      throw const SocketException('Simulated metadata GET socket outage');
    }
    if (customMediaResponse != null &&
        method == 'GET' &&
        url.queryParameters['alt'] == 'media') {
      return _MockMediaRequest(customMediaResponse!(url));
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
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, String> _values;
  _FakeHttpHeaders(this._values);

  @override
  String? value(String name) => _values[name.toLowerCase()];

  @override
  int get contentLength {
    final v = value(HttpHeaders.contentLengthHeader);
    return v == null ? -1 : (int.tryParse(v) ?? -1);
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = value.toString();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeMediaResponse extends Stream<List<int>>
    implements HttpClientResponse {
  @override
  final int statusCode;
  @override
  final HttpHeaders headers;
  final List<int> bodyBytes;

  _FakeMediaResponse({
    required this.statusCode,
    required Map<String, String> headers,
    required this.bodyBytes,
  }) : headers = _FakeHttpHeaders(
            {for (final e in headers.entries) e.key.toLowerCase(): e.value});

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.value(bodyBytes).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockMediaRequest implements HttpClientRequest {
  final HttpClientResponse _response;
  @override
  final HttpHeaders headers = _FakeHttpHeaders({});

  _MockMediaRequest(this._response);

  @override
  Future<HttpClientResponse> close() async => _response;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeGoogleAuthClient implements GoogleSignInAuthorizationClient {
  @override
  Future<GoogleSignInClientAuthorization?> authorizationForScopes(
    List<String> scopes,
  ) async =>
      const GoogleSignInClientAuthorization(accessToken: 'ya29.p05_valid_token');

  @override
  Future<GoogleSignInClientAuthorization> authorizeScopes(
    List<String> scopes,
  ) async =>
      const GoogleSignInClientAuthorization(accessToken: 'ya29.p05_valid_token');

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    bool promptIfNecessary = false,
  }) async =>
      {'Authorization': 'Bearer ya29.p05_valid_token'};

  @override
  Future<GoogleSignInServerAuthorization?> authorizeServer(
    List<String> scopes,
  ) async =>
      null;

  @override
  Future<void> clearAuthorizationToken({required String accessToken}) async {}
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

class _FakeGoogleSignIn implements GoogleSignIn {
  final _FakeGoogleAuthClient _authClient = _FakeGoogleAuthClient();

  @override
  GoogleSignInAuthorizationClient get authorizationClient => _authClient;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

List<int> _buildLegacyPreP04ArchiveBytes({
  required String providerUserId,
  required List<Folder> folders,
  required List<Note> notes,
}) {
  final foldersBytes = utf8.encode(BackupSerializer.serializeFolders(folders));
  final notesBytes = utf8.encode(BackupSerializer.serializeNotes(notes));
  final tasksBytes = utf8.encode(BackupSerializer.serializeTasks(const []));

  final checksums = <String, String>{
    BackupFormat.foldersDataFileName:
        BackupIntegrity.legacyPreP04Sha256Bytes(foldersBytes),
    BackupFormat.notesDataFileName:
        BackupIntegrity.legacyPreP04Sha256Bytes(notesBytes),
    BackupFormat.tasksDataFileName:
        BackupIntegrity.legacyPreP04Sha256Bytes(tasksBytes),
  };

  final unsignedManifest = BackupManifest(
    formatVersion: BackupFormat.formatVersion,
    backupId: 'bkp_legacy_p05_001',
    createdAt: DateTime.utc(2026, 1, 15, 10, 30, 0),
    databaseSchemaVersion: BackupFormat.databaseSchemaVersion,
    hashAlgorithm: null,
    identity: BackupManifestIdentity(
      provider: 'google',
      providerUserIdHash:
          BackupIntegrity.legacyPreP04Sha256String(providerUserId),
      email: 'p05@example.com',
    ),
    contents: BackupContentCounts(
      folders: folders.length,
      notes: notes.length,
      tasks: 0,
      attachments: 0,
    ),
    checksums: checksums,
  );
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
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DatabaseService dbService;
  late SessionManager sessionManager;
  late SqliteUserIdentityRepository identityRepo;
  late SqliteFoldersRepository foldersRepo;
  late SqliteNotesRepository notesRepo;
  late BackupEngine backupEngine;
  late RestoreEngine restoreEngine;

  late Directory workDir;
  late Directory backupDir;
  late Directory docsDir;

  late _P05LoopbackDriveServer driveServer;
  late _P05LoopbackHttpClient httpClient;
  late GoogleDriveBackupService driveService;

  const sentinelBytes = [9, 8, 7, 6, 5, 4, 3, 2, 1];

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
    workDir = Directory.systemTemp.createTempSync('quicknotes_p05_');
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
    backupEngine =
        BackupEngine(dbService: dbService, sessionManager: sessionManager);
    restoreEngine = RestoreEngine(
      dbService: dbService,
      sessionManager: sessionManager,
      backupEngine: backupEngine,
    );

    driveServer = _P05LoopbackDriveServer();
    await driveServer.start();
    httpClient = _P05LoopbackHttpClient(driveServer.port);
    driveService = GoogleDriveBackupService(
      googleSignIn: _FakeGoogleSignIn(),
      httpClient: httpClient,
      sessionManager: sessionManager,
      promptUserForScope: false,
    );
  });

  tearDown(() async {
    httpClient.close(force: true);
    await driveServer.stop();
    if (workDir.existsSync()) {
      workDir.deleteSync(recursive: true);
    }
  });

  Future<(String userId, File qnbFile, List<int> qnbBytes, String remoteFileId)>
      createAndUploadStandardBackup() async {
    final userId = await identityRepo.createCanonicalUserWithIdentity(
      provider: 'google',
      providerUserId: 'google_sub_p05',
      email: 'p05@example.com',
      displayName: 'P0-5 User',
    );
    await sessionManager.saveSession(
      userId: userId,
      sessionType: SessionType.google,
      accessToken: 'ya29.p05_valid_token',
      idToken: 'eyJ.p05.id_token',
    );
    final now = DateTime.utc(2026, 7, 1, 12, 0, 0);
    await foldersRepo.insertFolder(
      Folder(id: 'f_p05', userId: userId, name: 'P0-5 Folder', createdAt: now, updatedAt: now),
    );
    await notesRepo.insertNote(
      Note(
        id: 'n_p05',
        userId: userId,
        folderId: 'f_p05',
        title: 'P0-5 Standard Note',
        content: 'Protected cloud download',
        tags: const [],
        attachments: const [],
        createdAt: now,
        updatedAt: now,
        colorValue: 0,
      ),
    );
    final bkp = await backupEngine.createBackup(
      customBackupDir: backupDir,
      customDocumentsDir: docsDir,
    );
    expect(bkp.success, isTrue);
    final qnbFile = File(bkp.filePath!);
    final qnbBytes = qnbFile.readAsBytesSync();
    final meta = await driveService.uploadBackup(
      localBackupFile: qnbFile,
      manifest: bkp.validationResult!.manifest!,
    );
    return (userId, qnbFile, qnbBytes, meta.remoteFileId);
  }

  File createDestWithSentinel(String name) =>
      File(p.join(workDir.path, name))..writeAsBytesSync(sentinelBytes);

  Future<void> expectDownloadFailsPreservingSentinel({
    required String remoteFileId,
    required File destination,
    DriveStorageErrorType? expectedType,
  }) async {
    await expectLater(
      driveService.downloadBackup(
        remoteFileId: remoteFileId,
        destinationLocalFile: destination,
      ),
      throwsA(
        expectedType == null
            ? isA<DriveStorageException>()
            : isA<DriveStorageException>()
                .having((e) => e.type, 'type', expectedType),
      ),
    );
    expect(destination.existsSync(), isTrue);
    expect(destination.readAsBytesSync(), equals(sentinelBytes));
    expect(File('${destination.path}.tmp').existsSync(), isFalse);
  }

  group('P0-5 Google Drive Download Integrity', () {
    test('1-10. Metadata failures (404, 500, 502, 503, 429, 401, 403, network, malformed JSON, invalid/missing appProperties) fail closed & preserve destination', () async {
      final (_, _, _, remoteId) = await createAndUploadStandardBackup();
      final backupsFolderId = driveServer.entries.values
          .firstWhere((e) => e.isFolder && e.name == 'Backups')
          .id;

      // 1. Metadata HTTP 404
      driveServer.forcedMetadataStatusCode = 404;
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('meta_404.qnb'),
        expectedType: DriveStorageErrorType.backupNotFound,
      );

      // 2. Metadata HTTP 500
      driveServer.forcedMetadataStatusCode = 500;
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('meta_500.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );

      // 3. Metadata HTTP 502
      driveServer.forcedMetadataStatusCode = 502;
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('meta_502.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );

      // 4. Metadata HTTP 503
      driveServer.forcedMetadataStatusCode = 503;
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('meta_503.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );

      // 5. Metadata HTTP 429 after retry exhaustion (Retry-After: 0 keeps test fast)
      driveServer.forcedMetadataStatusCode = 429;
      driveServer.retryAfterSecondsHeader = 0;
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('meta_429.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );
      driveServer.retryAfterSecondsHeader = null;

      // 6. Metadata HTTP 401
      driveServer.forcedMetadataStatusCode = 401;
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('meta_401.qnb'),
        expectedType: DriveStorageErrorType.unauthenticated,
      );

      // 7. Metadata HTTP 403
      driveServer.forcedMetadataStatusCode = 403;
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('meta_403.qnb'),
        expectedType: DriveStorageErrorType.permissionDenied,
      );
      driveServer.forcedMetadataStatusCode = null;

      // 8. Metadata socket/network failure
      httpClient.throwSocketOnMetadataGet = true;
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('meta_socket.qnb'),
        expectedType: DriveStorageErrorType.networkUnavailable,
      );
      httpClient.throwSocketOnMetadataGet = false;

      // 9. Malformed metadata JSON (both invalid syntax and non-object JSON array)
      driveServer.forcedMetadataRawBody = '{bad_json';
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('meta_bad_json.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );
      driveServer.forcedMetadataRawBody = '[1, 2, 3]';
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('meta_array_json.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );
      driveServer.forcedMetadataRawBody = null;

      // 10. Malformed or missing appProperties (non-Map, non-String entry, absent appProperties)
      driveServer.seedFile(
        id: 'drv_props_list',
        name: 'bad_props_list.qnb',
        parentId: backupsFolderId,
        bytes: [1, 2, 3],
        rawAppProperties: ['not', 'a', 'map'],
      );
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: 'drv_props_list',
        destination: createDestWithSentinel('props_list.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );

      driveServer.seedFile(
        id: 'drv_props_nonstring',
        name: 'bad_props_nonstring.qnb',
        parentId: backupsFolderId,
        bytes: [1, 2, 3],
        rawAppProperties: {
          'sha256Checksum': 12345,
          'hashAlgorithm': 'sha256',
        },
      );
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: 'drv_props_nonstring',
        destination: createDestWithSentinel('props_nonstring.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );

      driveServer.omitAppPropertiesKeyOnMetadata = true;
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('props_absent.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );
    });

    test('11-17 & 27. Missing, empty, wrong-length, non-hex, uppercase, mismatched sha256Checksum fail closed; valid checksum succeeds', () async {
      final (_, _, qnbBytes, remoteId) = await createAndUploadStandardBackup();
      final backupsFolderId = driveServer.entries.values
          .firstWhere((e) => e.isFolder && e.name == 'Backups')
          .id;
      final validSha = crypto.sha256.convert(qnbBytes).toString();

      // 11. Missing sha256Checksum key
      driveServer.seedFile(
        id: 'drv_no_sha',
        name: 'no_sha.qnb',
        parentId: backupsFolderId,
        bytes: qnbBytes,
        rawAppProperties: {'providerUserIdHash': 'abc'},
      );
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: 'drv_no_sha',
        destination: createDestWithSentinel('no_sha.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );

      // 12. Empty sha256Checksum
      driveServer.seedFile(
        id: 'drv_empty_sha',
        name: 'empty_sha.qnb',
        parentId: backupsFolderId,
        bytes: qnbBytes,
        rawAppProperties: {'sha256Checksum': ''},
      );
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: 'drv_empty_sha',
        destination: createDestWithSentinel('empty_sha.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );

      // 13. Wrong-length sha256Checksum (63 hex and 65 hex)
      for (final badLen in [validSha.substring(0, 63), '${validSha}0']) {
        driveServer.seedFile(
          id: 'drv_len_${badLen.length}',
          name: 'len.qnb',
          parentId: backupsFolderId,
          bytes: qnbBytes,
          rawAppProperties: {
            'hashAlgorithm': 'sha256',
            'sha256Checksum': badLen,
          },
        );
        await expectDownloadFailsPreservingSentinel(
          remoteFileId: 'drv_len_${badLen.length}',
          destination: createDestWithSentinel('len_${badLen.length}.qnb'),
          expectedType: DriveStorageErrorType.downloadFailed,
        );
      }

      // 14. Non-hex sha256Checksum
      driveServer.seedFile(
        id: 'drv_nonhex',
        name: 'nonhex.qnb',
        parentId: backupsFolderId,
        bytes: qnbBytes,
        rawAppProperties: {
          'hashAlgorithm': 'sha256',
          'sha256Checksum': 'z' * 64,
        },
      );
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: 'drv_nonhex',
        destination: createDestWithSentinel('nonhex.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );

      // 15. Uppercase SHA-256 rejected under canonical lowercase contract
      driveServer.seedFile(
        id: 'drv_upper',
        name: 'upper.qnb',
        parentId: backupsFolderId,
        bytes: qnbBytes,
        rawAppProperties: {
          'hashAlgorithm': 'sha256',
          'sha256Checksum': validSha.toUpperCase(),
        },
      );
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: 'drv_upper',
        destination: createDestWithSentinel('upper.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );

      // 16 & 27. Checksum mismatch deletes .tmp and preserves pre-existing destination
      driveServer.corruptNextDownload = true;
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('mismatch_keep.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );

      // 17. Valid checksum succeeds and writes exact bytes cleanly without leftover .tmp
      final outOk = File(p.join(workDir.path, 'valid_ok.qnb'));
      await driveService.downloadBackup(
        remoteFileId: remoteId,
        destinationLocalFile: outOk,
      );
      expect(outOk.existsSync(), isTrue);
      expect(outOk.readAsBytesSync(), equals(qnbBytes));
      expect(File('${outOk.path}.tmp').existsSync(), isFalse);
    });

    test('18-22. hashAlgorithm contract, missing checksum rejection, legacy P0-4 compatibility, and cross-layer consistency', () async {
      final (userId, _, qnbBytes, remoteId) = await createAndUploadStandardBackup();
      final backupsFolderId = driveServer.entries.values
          .firstWhere((e) => e.isFolder && e.name == 'Backups')
          .id;
      final validSha = crypto.sha256.convert(qnbBytes).toString();

      // 18. hashAlgorithm=sha256 + missing or empty checksum -> reject
      for (final props in [
        {'hashAlgorithm': 'sha256'},
        {'hashAlgorithm': 'sha256', 'sha256Checksum': ''},
      ]) {
        final id = 'drv_sha_no_chk_${props.length}';
        driveServer.seedFile(
          id: id,
          name: '$id.qnb',
          parentId: backupsFolderId,
          bytes: qnbBytes,
          rawAppProperties: props,
        );
        await expectDownloadFailsPreservingSentinel(
          remoteFileId: id,
          destination: createDestWithSentinel('$id.qnb'),
          expectedType: DriveStorageErrorType.downloadFailed,
        );
      }

      // 19. Unsupported algorithm + valid checksum -> reject
      for (final badAlg in ['md5', 'sha1', 'legacy', '']) {
        final id = 'drv_alg_valid_${badAlg.isEmpty ? "empty" : badAlg}';
        driveServer.seedFile(
          id: id,
          name: '$id.qnb',
          parentId: backupsFolderId,
          bytes: qnbBytes,
          rawAppProperties: {
            'hashAlgorithm': badAlg,
            'sha256Checksum': validSha,
          },
        );
        await expectDownloadFailsPreservingSentinel(
          remoteFileId: id,
          destination: createDestWithSentinel('$id.qnb'),
          expectedType: DriveStorageErrorType.downloadFailed,
        );
      }

      // 20. Unsupported algorithm + missing checksum -> reject
      for (final badAlg in ['md5', 'sha1', 'legacy', '']) {
        final id = 'drv_alg_nochk_${badAlg.isEmpty ? "empty" : badAlg}';
        driveServer.seedFile(
          id: id,
          name: '$id.qnb',
          parentId: backupsFolderId,
          bytes: qnbBytes,
          rawAppProperties: {'hashAlgorithm': badAlg},
        );
        await expectDownloadFailsPreservingSentinel(
          remoteFileId: id,
          destination: createDestWithSentinel('$id.qnb'),
          expectedType: DriveStorageErrorType.downloadFailed,
        );
      }

      // 21. Existing pre-P0-4 legacy Drive backup (no hashAlgorithm key, no size key) downloads, verifies & restores cleanly
      final legacyBytes = _buildLegacyPreP04ArchiveBytes(
        providerUserId: 'google_sub_p05',
        folders: [
          Folder(
            id: 'f_leg',
            userId: userId,
            name: 'Legacy Folder',
            createdAt: DateTime.utc(2026, 1, 15),
            updatedAt: DateTime.utc(2026, 1, 15),
          ),
        ],
        notes: [
          Note(
            id: 'n_leg',
            userId: userId,
            folderId: 'f_leg',
            title: 'Legacy Pre-P0-4 Cloud Note',
            content: 'Legacy body',
            tags: const [],
            attachments: const [],
            createdAt: DateTime.utc(2026, 1, 15),
            updatedAt: DateTime.utc(2026, 1, 15),
            colorValue: 0,
          ),
        ],
      );
      driveServer.seedFile(
        id: 'drv_legacy_p05',
        name: 'legacy_20260115.qnb',
        parentId: backupsFolderId,
        bytes: legacyBytes,
        rawAppProperties: {
          'backupId': 'bkp_legacy_p05_001',
          'providerUserIdHash':
              BackupIntegrity.legacyPreP04Sha256String('google_sub_p05'),
          'sha256Checksum':
              BackupIntegrity.legacyPreP04Sha256Bytes(legacyBytes),
        },
        createdTime: DateTime.utc(2026, 1, 15),
      );
      driveServer.includeSizeInMetadata = false;
      final outLegacy = File(p.join(workDir.path, 'legacy_dl.qnb'));
      await driveService.downloadBackup(
        remoteFileId: 'drv_legacy_p05',
        destinationLocalFile: outLegacy,
      );
      driveServer.includeSizeInMetadata = true;
      final legacyRestore = await restoreEngine.restoreFromBackup(
        backupFilePath: outLegacy.path,
        customDocumentsDir: docsDir,
      );
      expect(legacyRestore.success, isTrue);
      expect((await notesRepo.getNotes()).single.title,
          equals('Legacy Pre-P0-4 Cloud Note'));

      // Cross-layer contradiction: Drive says hashAlgorithm='sha256', while inner manifest is pre-P0-4 legacy -> REJECT!
      driveServer.seedFile(
        id: 'drv_contradiction_leg_manifest',
        name: 'contradict.qnb',
        parentId: backupsFolderId,
        bytes: legacyBytes,
        rawAppProperties: {
          'hashAlgorithm': 'sha256',
          'sha256Checksum': crypto.sha256.convert(legacyBytes).toString(),
        },
      );
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: 'drv_contradiction_leg_manifest',
        destination: createDestWithSentinel('contradict.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );

      // 22. Standard P0-4 Drive backup downloads, validates, and restores cleanly
      final outStd = File(p.join(workDir.path, 'std_dl.qnb'));
      await driveService.downloadBackup(
        remoteFileId: remoteId,
        destinationLocalFile: outStd,
      );
      final stdRestore = await restoreEngine.restoreFromBackup(
        backupFilePath: outStd.path,
        customDocumentsDir: docsDir,
      );
      expect(stdRestore.success, isTrue);
      expect((await notesRepo.getNotes()).single.title,
          equals('P0-5 Standard Note'));
    });

    test('23-26 & 28-30. HTTP 206 partial content, Content-Length mismatch, Drive size mismatch fail closed & preserve destination; valid 200 succeeds', () async {
      final (_, _, qnbBytes, remoteId) = await createAndUploadStandardBackup();
      final backupsFolderId = driveServer.entries.values
          .firstWhere((e) => e.isFolder && e.name == 'Backups')
          .id;

      // 23 & 29. HTTP 206 Partial Content response rejected & sentinel preserved
      driveServer.forcedMediaStatusCode = 206;
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('partial_206.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );
      driveServer.forcedMediaStatusCode = null;

      // 24. HTTP 200 Content-Length mismatch rejected & sentinel preserved
      httpClient.customMediaResponse = (_) => _FakeMediaResponse(
            statusCode: 200,
            headers: {
              HttpHeaders.contentLengthHeader: '${qnbBytes.length}',
            },
            bodyBytes: qnbBytes.sublist(0, qnbBytes.length ~/ 2),
          );
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('content_len_mismatch.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );
      httpClient.customMediaResponse = null;

      // 25 & 30. Drive metadata size mismatch rejected & sentinel preserved
      driveServer.seedFile(
        id: 'drv_wrong_size',
        name: 'wrong_size.qnb',
        parentId: backupsFolderId,
        bytes: qnbBytes,
        rawSize: '${qnbBytes.length + 512}',
        rawAppProperties: {
          'hashAlgorithm': 'sha256',
          'sha256Checksum': crypto.sha256.convert(qnbBytes).toString(),
        },
      );
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: 'drv_wrong_size',
        destination: createDestWithSentinel('drive_size_mismatch.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );

      // 28. Explicit pre-existing destination preservation check on metadata failure + missing checksum
      driveServer.forcedMetadataStatusCode = 500;
      await expectDownloadFailsPreservingSentinel(
        remoteFileId: remoteId,
        destination: createDestWithSentinel('atomicity_meta_fail.qnb'),
        expectedType: DriveStorageErrorType.downloadFailed,
      );
      driveServer.forcedMetadataStatusCode = null;

      // 26. Valid 200 + matching Content-Length + matching Drive size + valid SHA-256 replaces sentinel atomically
      final finalOut = createDestWithSentinel('final_success.qnb');
      await driveService.downloadBackup(
        remoteFileId: remoteId,
        destinationLocalFile: finalOut,
      );
      expect(finalOut.readAsBytesSync(), equals(qnbBytes));
      expect(File('${finalOut.path}.tmp').existsSync(), isFalse);

      // Sanity: downloaded file validates strictly
      final valRes = await BackupValidator.validate(
        archiveInput: BackupArchiveInput.fromZipBytes(finalOut.readAsBytesSync()),
        expectedProviderUserIdHash:
            BackupIntegrity.sha256String('google_sub_p05'),
      );
      expect(valRes.isValid, isTrue);
    });

    test('31. BackupRestoreController.downloadAndRestoreCloudBackup fails closed before restore when Drive metadata/checksum fails & leaves local data untouched', () async {
      final (userId, _, qnbBytes, remoteId) = await createAndUploadStandardBackup();
      final backupsFolderId = driveServer.entries.values
          .firstWhere((e) => e.isFolder && e.name == 'Backups')
          .id;

      // Replace local note with a newer local-only note to verify restore never executes
      final db = await dbService.database;
      await db.delete('notes');
      await notesRepo.insertNote(
        Note(
          id: 'n_local_protected',
          userId: userId,
          folderId: 'f_p05',
          title: 'Local Protected Note',
          content: 'Must survive blocked cloud restore',
          tags: const [],
          attachments: const [],
          createdAt: DateTime.utc(2026, 7, 2),
          updatedAt: DateTime.utc(2026, 7, 2),
          colorValue: 0,
        ),
      );

      final controller = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: driveService,
        sessionManager: sessionManager,
        autoBackupScheduler: _NoOpAutoBackupScheduler(),
      );

      // 31a. Metadata GET 404 aborts download before RestoreEngine
      driveServer.forcedMetadataStatusCode = 404;
      final resMeta404 = await controller.downloadAndRestoreCloudBackup(
        remoteFileId: remoteId,
        tempDownloadDir: workDir,
        customDocumentsDir: docsDir,
      );
      driveServer.forcedMetadataStatusCode = null;
      expect(resMeta404, isNull);
      expect(controller.errorMessage, isNotNull);
      expect((await notesRepo.getNotes()).single.id, equals('n_local_protected'));

      // 31b. Seeded backup missing sha256Checksum aborts before RestoreEngine even though bytes are valid .qnb
      driveServer.seedFile(
        id: 'drv_ctrl_missing_sha',
        name: 'ctrl_missing_sha.qnb',
        parentId: backupsFolderId,
        bytes: qnbBytes,
        rawAppProperties: {
          'providerUserIdHash': BackupIntegrity.sha256String('google_sub_p05'),
        },
      );
      final resNoSha = await controller.downloadAndRestoreCloudBackup(
        remoteFileId: 'drv_ctrl_missing_sha',
        tempDownloadDir: workDir,
        customDocumentsDir: docsDir,
      );
      expect(resNoSha, isNull);
      expect(controller.errorMessage, isNotNull);
      expect((await notesRepo.getNotes()).single.id, equals('n_local_protected'));
      expect(
        File(p.join(workDir.path, 'downloaded_cloud_drv_ctrl_missing_sha.qnb'))
            .existsSync(),
        isFalse,
      );
    });
  });
}
