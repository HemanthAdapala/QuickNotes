import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/models/auto_backup_config.dart';
import 'package:quick_notes/models/auto_backup_frequency.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/repositories/auto_backup_settings_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/user_identity_repository.dart';
import 'package:quick_notes/services/backup/auto_backup_coordinator.dart';
import 'package:quick_notes/services/backup/auto_backup_scheduler.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_integrity.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/backup_result.dart';
import 'package:quick_notes/services/backup/backup_retention_manager.dart';
import 'package:quick_notes/services/backup/backup_storage_adapter.dart';
import 'package:quick_notes/services/backup/drive_storage_exception.dart';
import 'package:quick_notes/services/backup/google_drive_backup_service.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';

// ---------------------------------------------------------------------------
// Test Helpers: Pigeon Codec Mirror + Loopback Drive Server + Fake Accounts
// ---------------------------------------------------------------------------

class _TestPigeonCodec extends StandardMessageCodec {
  const _TestPigeonCodec();

  @override
  void writeValue(WriteBuffer buffer, Object? value) {
    if (value is _TestAuthorizeFailureReply) {
      buffer.putUint8(138);
      writeValue(buffer, <Object?>[
        _TestEnumTypeIndex(value.typeIndex),
        value.message,
        value.details,
      ]);
    } else if (value is _TestAuthorizeSuccessReply) {
      buffer.putUint8(139);
      writeValue(buffer, <Object?>[
        value.accessToken,
        null,
        value.grantedScopes,
      ]);
    } else if (value is _TestEnumTypeIndex) {
      buffer.putUint8(130);
      writeValue(buffer, value.index);
    } else {
      super.writeValue(buffer, value);
    }
  }

  @override
  Object? readValueOfType(int type, ReadBuffer buffer) {
    if (type == 131) {
      return readValue(buffer);
    }
    return super.readValueOfType(type, buffer);
  }
}

class _TestEnumTypeIndex {
  final int index;
  const _TestEnumTypeIndex(this.index);
}

class _TestAuthorizeFailureReply {
  final int typeIndex;
  final String? message;
  final String? details;
  const _TestAuthorizeFailureReply({
    required this.typeIndex,
    this.message,
    this.details,
  });
}

class _TestAuthorizeSuccessReply {
  final String? accessToken;
  final List<String> grantedScopes;
  const _TestAuthorizeSuccessReply({
    this.accessToken,
  }) : grantedScopes = const ['https://www.googleapis.com/auth/drive.file'];
}

class _MockGoogleAccount implements GoogleSignInAccount {
  @override
  final String id;
  @override
  final String email;
  @override
  final String? displayName = 'Test User';
  @override
  final String? photoUrl = null;
  @override
  final GoogleSignInAuthorizationClient authorizationClient;

  _MockGoogleAccount({
    required this.id,
    required this.email,
    required this.authorizationClient,
  });

  @override
  GoogleSignInAuthentication get authentication =>
      const GoogleSignInAuthentication(idToken: 'eyJ.mock.id');
}

class _MockAuthClient implements GoogleSignInAuthorizationClient {
  String? accessToken;
  Object? throwOnSilent;
  int silentCalls = 0;
  int interactiveCalls = 0;
  int clearTokenCalls = 0;
  final List<String> clearedTokens = [];

  _MockAuthClient({
    this.accessToken,
    this.throwOnSilent,
  });

  @override
  Future<GoogleSignInClientAuthorization?> authorizationForScopes(
    List<String> scopes,
  ) async {
    silentCalls++;
    if (throwOnSilent != null) {
      throw throwOnSilent!;
    }
    final tok = accessToken;
    if (tok == null || tok.isEmpty) return null;
    return GoogleSignInClientAuthorization(accessToken: tok);
  }

  @override
  Future<GoogleSignInClientAuthorization> authorizeScopes(
    List<String> scopes,
  ) async {
    interactiveCalls++;
    throw const GoogleSignInException(
      code: GoogleSignInExceptionCode.uiUnavailable,
      description: 'Interactive consent prohibited in background',
    );
  }

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    bool promptIfNecessary = false,
  }) async {
    final authz = await authorizationForScopes(scopes);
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
    clearTokenCalls++;
    clearedTokens.add(accessToken);
  }
}

class _RecordedDriveRequest {
  final String method;
  final String path;
  final String? authorization;
  final String? body;

  const _RecordedDriveRequest({
    required this.method,
    required this.path,
    this.authorization,
    this.body,
  });
}

class _LoopbackDriveServer {
  late HttpServer _server;
  int get port => _server.port;

  String aboutEmail = 'alice@example.com';
  final List<_RecordedDriveRequest> requests = [];
  final List<Map<String, dynamic>> entries = [];
  int _nextId = 1;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> stop() async {
    await _server.close(force: true);
  }

  Future<void> _handle(HttpRequest req) async {
    final bodyBytes = await req.fold<List<int>>([], (a, b) => a..addAll(b));
    final bodyStr = bodyBytes.isEmpty ? null : utf8.decode(bodyBytes, allowMalformed: true);
    requests.add(_RecordedDriveRequest(
      method: req.method,
      path: req.uri.path,
      authorization: req.headers.value('authorization'),
      body: bodyStr,
    ));

    req.response.headers.contentType = ContentType.json;

    if (req.method == 'GET' && req.uri.path == '/drive/v3/about') {
      req.response.statusCode = 200;
      req.response.write(jsonEncode({
        'user': {
          'emailAddress': aboutEmail,
          'permissionId': 'perm_${aboutEmail.hashCode}',
        },
      }));
      await req.response.close();
      return;
    }

    if (req.method == 'GET' && req.uri.path == '/drive/v3/files') {
      final q = req.uri.queryParameters['q'] ?? '';
      final wantFolder = q.contains('application/vnd.google-apps.folder');
      final matched = entries.where((e) {
        final isFolder =
            e['mimeType'] == 'application/vnd.google-apps.folder';
        if (wantFolder && !isFolder) return false;
        if (!wantFolder && isFolder) return false;
        return true;
      }).toList();
      req.response.statusCode = 200;
      req.response.write(jsonEncode({'files': matched}));
      await req.response.close();
      return;
    }

    if (req.method == 'POST' && req.uri.path == '/drive/v3/files') {
      final decoded = jsonDecode(bodyStr ?? '{}') as Map<String, dynamic>;
      final id = 'drv_folder_${_nextId++}';
      entries.add({
        'id': id,
        'name': decoded['name'],
        'mimeType': decoded['mimeType'],
        'parents': decoded['parents'] ?? const ['root'],
      });
      req.response.statusCode = 200;
      req.response.write(jsonEncode({'id': id, 'name': decoded['name']}));
      await req.response.close();
      return;
    }

    if (req.method == 'POST' && req.uri.path == '/upload/drive/v3/files') {
      final id = 'drv_file_${_nextId++}';
      entries.add({
        'id': id,
        'name': 'uploaded.qnb',
        'mimeType': 'application/octet-stream',
        'appProperties': <String, dynamic>{},
      });
      req.response.statusCode = 200;
      req.response.write(jsonEncode({
        'id': id,
        'name': 'uploaded.qnb',
        'size': '${bodyBytes.length}',
        'createdTime': DateTime.now().toUtc().toIso8601String(),
        'appProperties': <String, dynamic>{},
      }));
      await req.response.close();
      return;
    }

    req.response.statusCode = 404;
    await req.response.close();
  }
}

class _TestHttpOverrides extends HttpOverrides {}

class _LoopbackHttpClient implements HttpClient {
  final HttpClient _inner = HttpOverrides.runWithHttpOverrides(
    () => HttpClient()..idleTimeout = const Duration(milliseconds: 100),
    _TestHttpOverrides(),
  );
  final int port;
  int openUrlCount = 0;

  _LoopbackHttpClient(this.port);

  Uri _rewrite(Uri url) => Uri(
        scheme: 'http',
        host: InternetAddress.loopbackIPv4.address,
        port: port,
        path: url.path,
        queryParameters: url.queryParameters.isEmpty ? null : url.queryParameters,
      );

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    openUrlCount++;
    return _inner.openUrl(method, _rewrite(url));
  }

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DummyBackupEngine extends BackupEngine {
  int createCalls = 0;

  _DummyBackupEngine({required super.dbService, required super.sessionManager});

  @override
  Future<BackupResult> createBackup({
    Directory? customBackupDir,
    Directory? customDocumentsDir,
    BackupMode mode = BackupMode.manual,
  }) async {
    createCalls++;
    return super.createBackup(
      customBackupDir: customBackupDir,
      customDocumentsDir: customDocumentsDir,
      mode: mode,
    );
  }
}

class _NoopRetentionManager extends BackupRetentionManager {
  @override
  Future<int> pruneGoogleDriveBackups({
    required BackupStorageAdapter storageAdapter,
    required String userId,
    int maxRetained = BackupRetentionManager.defaultMaxGoogleDriveBackups,
  }) async =>
      0;
}

BackupManifest _sampleManifest(String googleSub) {
  return BackupManifest(
    backupId: 'bkp_test_001',
    createdAt: DateTime.utc(2026, 6, 1, 12),
    identity: BackupManifestIdentity(
      provider: 'google',
      providerUserIdHash: BackupIntegrity.sha256String(googleSub),
    ),
    contents: BackupContentCounts(
      folders: 0,
      notes: 1,
      tasks: 0,
      attachments: 0,
    ),
    checksums: const {'manifest': 'abc'},
  );
}

Future<void> _childIsolateCheckLock(List<Object?> args) async {
  final replyPort = args[0]! as SendPort;
  final lockFilePath = args[1]! as String;
  final lock = BackupOperationLock();
  final lockFile = File(lockFilePath);
  final lockedGlobally = await lock.isLockedGlobally(lockFile: lockFile);
  final acquired = await lock.acquire(
    operation: 'bg_worker',
    userId: 'usr_a',
    lockFile: lockFile,
  );
  if (acquired) {
    await lock.release();
  }
  replyPort.send(<String, bool>{
    'lockedGlobally': lockedGlobally,
    'acquired': acquired,
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workDir;
  late Directory docsDir;
  late File lockFile;
  late DatabaseService dbService;
  late SessionManager sessionManager;
  late SqliteUserIdentityRepository identityRepo;
  late SqliteNotesRepository notesRepo;
  late AutoBackupSettingsRepository settingsRepo;
  late _LoopbackDriveServer driveServer;
  late _LoopbackHttpClient httpClient;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => Directory.systemTemp.path,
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
    workDir = Directory.systemTemp.createTempSync('quicknotes_bg_iso_');
    docsDir = Directory(p.join(workDir.path, 'docs'))..createSync();
    lockFile = File(p.join(workDir.path, 'test_backup.lock'));
    BackupOperationLock().resetLocalState();
    BackupOperationLock().setCustomLockFile(lockFile);

    SharedPreferences.setMockInitialValues({});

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
    notesRepo = SqliteNotesRepository(dbService: dbService);
    settingsRepo = AutoBackupSettingsRepository();

    driveServer = _LoopbackDriveServer();
    await driveServer.start();
    httpClient = _LoopbackHttpClient(driveServer.port);
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(
      'dev.flutter.pigeon.google_sign_in_android.GoogleSignInApi.authorize',
      null,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(
      'dev.flutter.pigeon.google_sign_in_android.GoogleSignInApi.clearAuthorizationToken',
      null,
    );
    BackupOperationLock().resetLocalState();
    BackupOperationLock().setCustomLockFile(null);
    httpClient.close(force: true);
    await driveServer.stop();
    if (workDir.existsSync()) {
      workDir.deleteSync(recursive: true);
    }
  });

  Future<String> setupGoogleUser({
    required String sub,
    required String email,
    String name = 'Alice',
  }) async {
    final userId = await identityRepo.createCanonicalUserWithIdentity(
      provider: 'google',
      providerUserId: sub,
      email: email,
      displayName: name,
    );
    await sessionManager.saveSession(
      userId: userId,
      sessionType: SessionType.google,
    );
    return userId;
  }

  group('Background Google Drive Auth & WorkManager Identity Isolation (A-L)', () {
    test(
      'A. Cold start / WorkManager (currentAccount == null) pins Android Pigeon authorize request to user_identities.email',
      () async {
        await setupGoogleUser(
          sub: 'sub_alice_01',
          email: 'alice@example.com',
        );

        String? capturedAccountEmail;
        bool? capturedPromptIfUnauthorized;
        List<Object?>? capturedScopes;
        const codec = _TestPigeonCodec();

        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMessageHandler(
          'dev.flutter.pigeon.google_sign_in_android.GoogleSignInApi.authorize',
          (ByteData? message) async {
            final args = codec.decodeMessage(message) as List<Object?>;
            final reqList = args[0] as List<Object?>;
            capturedScopes = (reqList[0] as List<Object?>).cast<String>();
            capturedAccountEmail = reqList[2] as String?;
            capturedPromptIfUnauthorized = args[1] as bool?;
            return codec.encodeMessage(<Object?>[
              const _TestAuthorizeSuccessReply(
                accessToken: 'ya29.alice_pinned_bg_token',
              ),
            ]);
          },
        );

        final service = GoogleDriveBackupService(
          accountProvider: () => null, // Simulate headless WorkManager isolate
          httpClient: httpClient,
          sessionManager: sessionManager,
          userIdentityRepository: identityRepo,
          verifyDriveAccountIdentity: true,
          nonInteractive: true,
          promptUserForScope: false,
        );

        final status = await service.checkDriveAuthorizationStatus();
        expect(status.isAuthorized, isTrue);
        expect(capturedAccountEmail, equals('alice@example.com'));
        expect(capturedPromptIfUnauthorized, isFalse);
        expect(
          capturedScopes,
          equals(['https://www.googleapis.com/auth/drive.file']),
        );

        // Verify unauthorized Pigeon reply cleanly maps to reauthRequired without prompt
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMessageHandler(
          'dev.flutter.pigeon.google_sign_in_android.GoogleSignInApi.authorize',
          (ByteData? message) async {
            return codec.encodeMessage(<Object?>[
              const _TestAuthorizeFailureReply(
                typeIndex: 0,
                message: 'Needs user consent',
                details: null,
              ),
            ]);
          },
        );
        final unauthStatus = await service.checkDriveAuthorizationStatus();
        expect(unauthStatus.isReauthRequired, isTrue);
      },
    );

    test(
      'B. Headless / WorkManager fails closed without email binding (never calls unscoped Pigeon authorize)',
      () async {
        final userId = await identityRepo.createCanonicalUserWithIdentity(
          provider: 'google',
          providerUserId: 'sub_no_email',
          email: '',
          displayName: 'No Email',
        );
        await sessionManager.saveSession(
          userId: userId,
          sessionType: SessionType.google,
        );

        int pigeonCalls = 0;
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMessageHandler(
          'dev.flutter.pigeon.google_sign_in_android.GoogleSignInApi.authorize',
          (_) async {
            pigeonCalls++;
            return null;
          },
        );

        await settingsRepo.updateFrequency(userId, AutoBackupFrequency.daily);
        final backupEngine = _DummyBackupEngine(
          dbService: dbService,
          sessionManager: sessionManager,
        );
        final coordinator = AutoBackupCoordinator(
          settingsRepository: settingsRepo,
          sessionManager: sessionManager,
          backupEngine: backupEngine,
          userIdentityRepository: identityRepo,
          documentsDirectoryProvider: () async => docsDir,
          retentionManager: _NoopRetentionManager(),
        );

        final workerResult = await executeAutoBackupTask(
          taskName: 'com.quicknotes.auto_backup.periodic',
          inputData: {'userId': userId},
          coordinator: coordinator,
          sessionManager: sessionManager,
          settingsRepository: settingsRepo,
        );

        expect(workerResult, isTrue, reason: 'Missing identity stops retry loop');
        expect(pigeonCalls, equals(0));
        expect(backupEngine.createCalls, equals(0));
        expect(httpClient.openUrlCount, equals(0));
        final cfg = await settingsRepo.getConfig(userId);
        expect(cfg.status, equals(AutoBackupStatus.reauthRequired));
      },
    );

    test(
      'C. In-memory currentAccount mismatch (account.id/email != SQLite user_identities) fails closed with 0 HTTP calls',
      () async {
        await setupGoogleUser(
          sub: 'sub_alice_expected',
          email: 'alice@example.com',
        );

        final wrongAccountClient = _MockAuthClient(
          accessToken: 'ya29.wrong_account_token',
        );
        final wrongAccount = _MockGoogleAccount(
          id: 'sub_bob_wrong',
          email: 'bob@example.com',
          authorizationClient: wrongAccountClient,
        );

        final service = GoogleDriveBackupService(
          accountProvider: () => wrongAccount,
          httpClient: httpClient,
          sessionManager: sessionManager,
          userIdentityRepository: identityRepo,
          verifyDriveAccountIdentity: true,
          nonInteractive: true,
          promptUserForScope: false,
        );

        final authCheck = await service.checkDriveAuthorizationStatus();
        expect(authCheck.isReauthRequired, isTrue);
        expect(wrongAccountClient.silentCalls, equals(0));
        expect(httpClient.openUrlCount, equals(0));

        final file = File(p.join(workDir.path, 'mismatch.qnb'))
          ..writeAsBytesSync([1, 2, 3]);
        await expectLater(
          service.uploadBackup(
            localBackupFile: file,
            manifest: _sampleManifest('sub_alice_expected'),
          ),
          throwsA(
            isA<DriveStorageException>().having(
              (e) => e.type,
              'type',
              DriveStorageErrorType.unauthenticated,
            ),
          ),
        );
        expect(httpClient.openUrlCount, equals(0));
      },
    );

    test(
      'D. Drive token belonging to wrong account fails closed on /drive/v3/about BEFORE folder creation or upload, clearing token cache',
      () async {
        await setupGoogleUser(
          sub: 'sub_alice_01',
          email: 'alice@example.com',
        );
        driveServer.aboutEmail = 'attacker@gmail.com'; // Token belongs to attacker

        final authClient = _MockAuthClient(
          accessToken: 'ya29.token_owned_by_attacker',
        );
        final account = _MockGoogleAccount(
          id: 'sub_alice_01',
          email: 'alice@example.com',
          authorizationClient: authClient,
        );

        final service = GoogleDriveBackupService(
          accountProvider: () => account,
          httpClient: httpClient,
          sessionManager: sessionManager,
          userIdentityRepository: identityRepo,
          verifyDriveAccountIdentity: true,
          nonInteractive: true,
          promptUserForScope: false,
        );

        final file = File(p.join(workDir.path, 'secret_alice.qnb'))
          ..writeAsBytesSync([9, 8, 7]);
        await expectLater(
          service.uploadBackup(
            localBackupFile: file,
            manifest: _sampleManifest('sub_alice_01'),
          ),
          throwsA(
            isA<DriveStorageException>().having(
              (e) => e.type,
              'type',
              DriveStorageErrorType.unauthenticated,
            ),
          ),
        );

        expect(
          driveServer.requests.map((r) => '${r.method} ${r.path}').toList(),
          equals(['GET /drive/v3/about']),
        );
        expect(driveServer.entries, isEmpty);
        expect(authClient.clearTokenCalls, equals(1));
        expect(
          authClient.clearedTokens,
          equals(['ya29.token_owned_by_attacker']),
        );
      },
    );

    test(
      'E. Matching Drive token ownership (case-insensitive email) passes /drive/v3/about and completes headless upload',
      () async {
        final userId = await setupGoogleUser(
          sub: 'sub_alice_01',
          email: 'alice@example.com',
        );
        driveServer.aboutEmail = 'Alice@Example.com';

        const codec = _TestPigeonCodec();
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMessageHandler(
          'dev.flutter.pigeon.google_sign_in_android.GoogleSignInApi.authorize',
          (ByteData? message) async {
            final args = codec.decodeMessage(message) as List<Object?>;
            final reqList = args[0] as List<Object?>;
            expect(reqList[2], equals('alice@example.com'));
            return codec.encodeMessage(<Object?>[
              const _TestAuthorizeSuccessReply(
                accessToken: 'ya29.alice_verified_token',
              ),
            ]);
          },
        );

        await notesRepo.insertNote(Note(
          id: 'note_bg_1',
          userId: userId,
          title: 'Background Note',
          content: 'Safe isolation',
          tags: const [],
          attachments: const [],
          createdAt: DateTime.utc(2026, 6, 1),
          updatedAt: DateTime.utc(2026, 6, 1),
          colorValue: 0,
        ));

        final service = GoogleDriveBackupService(
          accountProvider: () => null, // Headless cold start
          httpClient: httpClient,
          sessionManager: sessionManager,
          userIdentityRepository: identityRepo,
          verifyDriveAccountIdentity: true,
          defaultBackupType: 'automatic',
          nonInteractive: true,
          promptUserForScope: false,
        );

        final backupRes = await BackupEngine(
          dbService: dbService,
          sessionManager: sessionManager,
        ).createBackup(
          customBackupDir: workDir,
          customDocumentsDir: docsDir,
          mode: BackupMode.automatic,
        );
        expect(backupRes.success, isTrue);

        final uploaded = await service.uploadBackup(
          localBackupFile: File(backupRes.filePath!),
          manifest: backupRes.validationResult!.manifest!,
          backupType: 'automatic',
          nonInteractive: true,
        );
        expect(uploaded.remoteFileId, isNotEmpty);

        final aboutCalls = driveServer.requests
            .where((r) => r.method == 'GET' && r.path == '/drive/v3/about')
            .length;
        expect(aboutCalls, equals(1), reason: 'Verified once per token');
        expect(
          driveServer.requests.last.path,
          equals('/upload/drive/v3/files'),
        );
      },
    );

    test(
      'F. Scheduled job for User A aborts immediately when active session switched to User B',
      () async {
        final userA = await identityRepo.createCanonicalUserWithIdentity(
          provider: 'google',
          providerUserId: 'sub_a',
          email: 'a@example.com',
          displayName: 'User A',
        );
        final userB = await setupGoogleUser(
          sub: 'sub_b',
          email: 'b@example.com',
          name: 'User B',
        );

        await settingsRepo.updateFrequency(userA, AutoBackupFrequency.daily);
        await settingsRepo.updateFrequency(userB, AutoBackupFrequency.daily);

        final backupEngine = _DummyBackupEngine(
          dbService: dbService,
          sessionManager: sessionManager,
        );
        final coordinator = AutoBackupCoordinator(
          settingsRepository: settingsRepo,
          sessionManager: sessionManager,
          backupEngine: backupEngine,
          userIdentityRepository: identityRepo,
          documentsDirectoryProvider: () async => docsDir,
          retentionManager: _NoopRetentionManager(),
        );

        final ok = await executeAutoBackupTask(
          taskName: 'com.quicknotes.auto_backup.periodic',
          inputData: {'userId': userA}, // Stale job for User A
          coordinator: coordinator,
          sessionManager: sessionManager,
          settingsRepository: settingsRepo,
        );

        expect(ok, isTrue);
        expect(backupEngine.createCalls, equals(0));
        expect(httpClient.openUrlCount, equals(0));
      },
    );

    test(
      'G. Scheduled job aborts cleanly when user is signed out (activeUserId == null)',
      () async {
        final userA = await setupGoogleUser(
          sub: 'sub_a',
          email: 'a@example.com',
        );
        await settingsRepo.updateFrequency(userA, AutoBackupFrequency.daily);
        await sessionManager.clearSession();

        final backupEngine = _DummyBackupEngine(
          dbService: dbService,
          sessionManager: sessionManager,
        );
        final coordinator = AutoBackupCoordinator(
          settingsRepository: settingsRepo,
          sessionManager: sessionManager,
          backupEngine: backupEngine,
          userIdentityRepository: identityRepo,
          documentsDirectoryProvider: () async => docsDir,
          retentionManager: _NoopRetentionManager(),
        );

        final ok = await executeAutoBackupTask(
          taskName: 'com.quicknotes.auto_backup.periodic',
          inputData: {'userId': userA},
          coordinator: coordinator,
          sessionManager: sessionManager,
          settingsRepository: settingsRepo,
        );

        expect(ok, isTrue);
        expect(backupEngine.createCalls, equals(0));
        expect(httpClient.openUrlCount, equals(0));
      },
    );

    test(
      'H. Deleted canonical user row in SQLite fails closed even when SessionManager holds userId',
      () async {
        final deletedUserId = await setupGoogleUser(
          sub: 'sub_deleted',
          email: 'deleted@example.com',
        );
        await identityRepo.purgeUserAccountData(deletedUserId);
        // Simulate stale SessionManager still holding deletedUserId
        expect(sessionManager.activeUserId, equals(deletedUserId));

        final backupEngine = _DummyBackupEngine(
          dbService: dbService,
          sessionManager: sessionManager,
        );
        final coordinator = AutoBackupCoordinator(
          settingsRepository: settingsRepo,
          sessionManager: sessionManager,
          backupEngine: backupEngine,
          userIdentityRepository: identityRepo,
          documentsDirectoryProvider: () async => docsDir,
          retentionManager: _NoopRetentionManager(),
        );

        final eligibility = await coordinator.checkEligibility(
          targetUserId: deletedUserId,
        );
        expect(eligibility.isEligible, isFalse);
        expect(eligibility.reason, equals(AutoBackupIneligibilityReason.noActiveUser));

        final result = await coordinator.runBackupNow(targetUserId: deletedUserId);
        expect(result.isSkipped, isTrue);
        expect(backupEngine.createCalls, equals(0));
        expect(httpClient.openUrlCount, equals(0));
      },
    );

    test(
      'I. Google session without user_identities row fails closed with reauthRequired and zero Drive calls',
      () async {
        final userId = await setupGoogleUser(
          sub: 'sub_orphan',
          email: 'orphan@example.com',
        );
        final db = await dbService.database;
        await db.delete(
          'user_identities',
          where: 'userId = ?',
          whereArgs: [userId],
        );

        await settingsRepo.updateFrequency(userId, AutoBackupFrequency.daily);
        final backupEngine = _DummyBackupEngine(
          dbService: dbService,
          sessionManager: sessionManager,
        );
        final coordinator = AutoBackupCoordinator(
          settingsRepository: settingsRepo,
          sessionManager: sessionManager,
          backupEngine: backupEngine,
          userIdentityRepository: identityRepo,
          documentsDirectoryProvider: () async => docsDir,
          retentionManager: _NoopRetentionManager(),
        );

        final workerResult = await executeAutoBackupTask(
          taskName: 'com.quicknotes.auto_backup.periodic',
          inputData: {'userId': userId},
          coordinator: coordinator,
          sessionManager: sessionManager,
          settingsRepository: settingsRepo,
        );

        expect(workerResult, isTrue);
        expect(backupEngine.createCalls, equals(0));
        expect(httpClient.openUrlCount, equals(0));
        final cfg = await settingsRepo.getConfig(userId);
        expect(cfg.status, equals(AutoBackupStatus.reauthRequired));
      },
    );

    test(
      'J. Revoked / missing drive.file scope returns reauthRequired without prompting UI or triggering retry loop',
      () async {
        final userId = await setupGoogleUser(
          sub: 'sub_revoked',
          email: 'revoked@example.com',
        );
        await settingsRepo.updateFrequency(userId, AutoBackupFrequency.daily);

        final revokedClient = _MockAuthClient(accessToken: null);
        final backupEngine = _DummyBackupEngine(
          dbService: dbService,
          sessionManager: sessionManager,
        );
        final coordinator = AutoBackupCoordinator(
          settingsRepository: settingsRepo,
          sessionManager: sessionManager,
          backupEngine: backupEngine,
          authorizationClient: revokedClient,
          userIdentityRepository: identityRepo,
          documentsDirectoryProvider: () async => docsDir,
          retentionManager: _NoopRetentionManager(),
        );

        final workerOk = await executeAutoBackupTask(
          taskName: 'com.quicknotes.auto_backup.periodic',
          inputData: {'userId': userId},
          coordinator: coordinator,
          sessionManager: sessionManager,
          settingsRepository: settingsRepo,
        );

        expect(workerOk, isTrue);
        expect(revokedClient.silentCalls, equals(1));
        expect(revokedClient.interactiveCalls, equals(0));
        expect(backupEngine.createCalls, equals(0));
        final cfg = await settingsRepo.getConfig(userId);
        expect(cfg.status, equals(AutoBackupStatus.reauthRequired));
      },
    );

    test(
      'K. Transient network / Play Services failure during Drive check marks failed (not reauthRequired) and returns false for backoff retry',
      () async {
        final userId = await setupGoogleUser(
          sub: 'sub_transient',
          email: 'transient@example.com',
        );
        await settingsRepo.updateFrequency(userId, AutoBackupFrequency.daily);

        final transientClient = _MockAuthClient(
          throwOnSilent: const GoogleSignInException(
            code: GoogleSignInExceptionCode.interrupted,
            description: '7: NETWORK_ERROR while fetching token',
          ),
        );
        final service = GoogleDriveBackupService(
          authorizationClient: transientClient,
          httpClient: httpClient,
          sessionManager: sessionManager,
          userIdentityRepository: identityRepo,
          nonInteractive: true,
          promptUserForScope: false,
        );

        final check = await service.checkDriveAuthorizationStatus();
        expect(check.isTransientFailure, isTrue);

        final backupEngine = _DummyBackupEngine(
          dbService: dbService,
          sessionManager: sessionManager,
        );
        final coordinator = AutoBackupCoordinator(
          settingsRepository: settingsRepo,
          sessionManager: sessionManager,
          backupEngine: backupEngine,
          authorizationClient: transientClient,
          userIdentityRepository: identityRepo,
          documentsDirectoryProvider: () async => docsDir,
          retentionManager: _NoopRetentionManager(),
        );

        final workerOk = await executeAutoBackupTask(
          taskName: 'com.quicknotes.auto_backup.periodic',
          inputData: {'userId': userId},
          coordinator: coordinator,
          sessionManager: sessionManager,
          settingsRepository: settingsRepo,
        );

        expect(
          workerOk,
          isFalse,
          reason: 'Transient Play Services/network errors must request WorkManager retry',
        );
        final cfg = await settingsRepo.getConfig(userId);
        expect(cfg.status, equals(AutoBackupStatus.failed));
      },
    );

    test(
      'L. Cross-isolate safety: SessionManager/settings reload refreshes disk changes AND same-PID BackupOperationLock blocks second isolate',
      () async {
        // 1. Reload boundaries on singleton SessionManager & AutoBackupSettingsRepository
        await sessionManager.saveSession(
          userId: 'usr_iso_1',
          sessionType: SessionType.offline,
        );
        await settingsRepo.updateFrequency(
          'usr_iso_1',
          AutoBackupFrequency.daily,
        );
        await sessionManager.reload();
        final reloadedCfg = await settingsRepo.getConfig(
          'usr_iso_1',
          reload: true,
        );
        expect(sessionManager.activeUserId, equals('usr_iso_1'));
        expect(reloadedCfg.frequency, equals(AutoBackupFrequency.daily));

        // 2. Same-PID dual-isolate mutual exclusion via BackupOperationLock
        final lock = BackupOperationLock();
        final primaryAcquired = await lock.acquire(
          operation: 'manual_backup',
          userId: 'usr_iso_1',
          lockFile: lockFile,
        );
        expect(primaryAcquired, isTrue);

        Future<Map<String, bool>> probeInSecondaryIsolate() async {
          final rp = ReceivePort();
          await Isolate.spawn(_childIsolateCheckLock, [rp.sendPort, lockFile.path]);
          final res = await rp.first as Map<String, bool>;
          rp.close();
          return res;
        }

        final whileHeld = await probeInSecondaryIsolate();
        expect(whileHeld['lockedGlobally'], isTrue);
        expect(whileHeld['acquired'], isFalse);

        await lock.release();

        final afterRelease = await probeInSecondaryIsolate();
        expect(afterRelease['lockedGlobally'], isFalse);
        expect(afterRelease['acquired'], isTrue);
      },
    );
  });
}
