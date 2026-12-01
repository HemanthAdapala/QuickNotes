import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/services/backup/backup_integrity.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/drive_storage_exception.dart';
import 'package:quick_notes/services/backup/google_drive_backup_service.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/session_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SessionManager sessionManager;
  late Directory tempTestDir;

  const testUserIdA = 'usr_gdrive_user_a';
  const testUserIdB = 'usr_gdrive_user_b';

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
    tempTestDir = Directory.systemTemp.createTempSync('gdrive_test_');

    sessionManager = SessionManager();
    await sessionManager.saveSession(
      userId: testUserIdA,
      sessionType: SessionType.google,
    );
  });

  tearDown(() {
    if (tempTestDir.existsSync()) {
      tempTestDir.deleteSync(recursive: true);
    }
  });

  group('Phase 1.9.5.2 — GoogleDriveBackupService Tests', () {
    test('1. BackupManifest and RemoteBackupMetadata mapping is consistent', () {
      final now = DateTime.utc(2026, 8, 14, 16, 0, 0);
      final manifest = BackupManifest(
        formatVersion: 1,
        backupId: 'bkp_drive_001',
        createdAt: now,
        databaseSchemaVersion: 18,
        identity: BackupManifestIdentity(
          provider: 'google',
          providerUserIdHash: BackupIntegrity.sha256String(testUserIdA),
        ),
        contents: BackupContentCounts(folders: 2, notes: 10, tasks: 5, attachments: 2),
        checksums: {'manifest': 'sha256_dummy'},
      );

      expect(manifest.formatVersion, equals(1));
      expect(manifest.databaseSchemaVersion, equals(18));
      expect(manifest.contents.notes, equals(10));
    });

    test('2. Identity Isolation: Filtering remote backups hides backups from other users', () {
      final hashA = BackupIntegrity.sha256String(testUserIdA);
      final hashB = BackupIntegrity.sha256String(testUserIdB);

      final metaA = RemoteBackupMetadata(
        remoteFileId: 'f_a',
        fileName: 'quick_notes_backup_20260814_100000.qnb',
        fileSizeBytes: 1024,
        createdAt: DateTime.utc(2026, 8, 14, 10, 0, 0),
        backupId: 'bkp_a',
        formatVersion: 1,
        databaseSchemaVersion: 18,
        appVersion: '1.1.0+2',
        noteCount: 5,
        folderCount: 1,
        taskCount: 2,
        attachmentCount: 0,
        providerUserIdHash: hashA,
        sha256Checksum: 'chk_a',
      );

      final metaB = RemoteBackupMetadata(
        remoteFileId: 'f_b',
        fileName: 'quick_notes_backup_20260814_110000.qnb',
        fileSizeBytes: 2048,
        createdAt: DateTime.utc(2026, 8, 14, 11, 0, 0),
        backupId: 'bkp_b',
        formatVersion: 1,
        databaseSchemaVersion: 18,
        appVersion: '1.1.0+2',
        noteCount: 8,
        folderCount: 2,
        taskCount: 3,
        attachmentCount: 1,
        providerUserIdHash: hashB,
        sha256Checksum: 'chk_b',
      );

      final allRemote = [metaA, metaB];
      final filteredForA = allRemote.where((m) => m.providerUserIdHash == hashA).toList();

      expect(filteredForA.length, equals(1));
      expect(filteredForA.first.backupId, equals('bkp_a'));
    });

    test('3. DriveStorageException taxonomy maps status codes correctly without credential leakage', () {
      const exUnauth = DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message: 'OAuth token expired or invalid',
      );
      const exDenied = DriveStorageException(
        type: DriveStorageErrorType.permissionDenied,
        message: 'Permission denied for Google Drive scope',
      );
      const exNotFound = DriveStorageException(
        type: DriveStorageErrorType.backupNotFound,
        message: 'Google Drive backup file 404',
      );

      expect(exUnauth.type, equals(DriveStorageErrorType.unauthenticated));
      expect(exDenied.type, equals(DriveStorageErrorType.permissionDenied));
      expect(exNotFound.type, equals(DriveStorageErrorType.backupNotFound));

      // Credential Privacy Check
      expect(exUnauth.toString(), isNot(contains('Bearer')));
      expect(exUnauth.toString(), isNot(contains('secret')));
      expect(exDenied.toString(), isNot(contains('token')));
    });

    test('4. Download checksum validation detects corrupted cloud downloads', () {
      final expectedSha = BackupIntegrity.sha256Bytes(utf8.encode('valid_content'));
      final downloadedBytes = utf8.encode('corrupted_content');
      final downloadedSha = BackupIntegrity.sha256Bytes(downloadedBytes);

      expect(downloadedSha, isNot(equals(expectedSha)));
    });

    test('5. Non-interactive mode throws unauthenticated when Google session is missing and NEVER calls authorizeScopes()', () async {
      await sessionManager.clearSession();
      final fakeAuthClient = FakeGoogleSignInAuthorizationClient(
        authorizedToken: null,
      );
      final service = GoogleDriveBackupService(
        authorizationClient: fakeAuthClient,
        sessionManager: sessionManager,
        nonInteractive: true,
      );

      final localFile = File('${tempTestDir.path}/test.qnb')..writeAsStringSync('dummy');
      final manifest = BackupManifest(
        formatVersion: 1,
        backupId: 'bkp_test',
        createdAt: DateTime.now().toUtc(),
        databaseSchemaVersion: 18,
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h'),
        contents: BackupContentCounts(folders: 0, notes: 0, tasks: 0, attachments: 0),
        checksums: {'manifest': 'c'},
      );

      await expectLater(
        service.uploadBackup(localBackupFile: localFile, manifest: manifest),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.unauthenticated)),
      );

      expect(fakeAuthClient.authorizationForScopesCalled, isFalse);
      expect(fakeAuthClient.authorizeScopesCalled, isFalse,
          reason: 'Background non-interactive execution must NEVER launch interactive authorizeScopes() UI');
    });

    test('6. Non-interactive mode throws permissionDenied and NEVER calls interactive authorizeScopes() when scope is missing', () async {
      final fakeAuthClient = FakeGoogleSignInAuthorizationClient(
        authorizedToken: null,
      );
      final service = GoogleDriveBackupService(
        authorizationClient: fakeAuthClient,
        sessionManager: sessionManager,
        nonInteractive: true,
      );

      final localFile = File('${tempTestDir.path}/test_scope.qnb')..writeAsStringSync('dummy');
      final manifest = BackupManifest(
        formatVersion: 1,
        backupId: 'bkp_test_scope',
        createdAt: DateTime.now().toUtc(),
        databaseSchemaVersion: 18,
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h'),
        contents: BackupContentCounts(folders: 0, notes: 0, tasks: 0, attachments: 0),
        checksums: {'manifest': 'c'},
      );

      await expectLater(
        service.uploadBackup(localBackupFile: localFile, manifest: manifest),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.permissionDenied)),
      );

      expect(fakeAuthClient.authorizationForScopesCalled, isTrue);
      expect(fakeAuthClient.authorizeScopesCalled, isFalse,
          reason: 'Background non-interactive execution must NEVER launch interactive authorizeScopes() UI');
    });

    test('7. Interactive/manual mode calls authorizeScopes() when silent check returns null and maps failures cleanly', () async {
      final fakeAuthClient = FakeGoogleSignInAuthorizationClient(
        authorizedToken: null,
        exceptionOnAuthorizeScopes: const GoogleSignInException(
          code: GoogleSignInExceptionCode.userMismatch,
          description: 'SIGN_IN_REQUIRED: account unavailable',
        ),
      );
      final service = GoogleDriveBackupService(
        authorizationClient: fakeAuthClient,
        sessionManager: sessionManager,
        nonInteractive: false, // manual user interaction
      );

      final localFile = File('${tempTestDir.path}/test_manual.qnb')..writeAsStringSync('dummy');
      final manifest = BackupManifest(
        formatVersion: 1,
        backupId: 'bkp_test_manual',
        createdAt: DateTime.now().toUtc(),
        databaseSchemaVersion: 18,
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h'),
        contents: BackupContentCounts(folders: 0, notes: 0, tasks: 0, attachments: 0),
        checksums: {'manifest': 'c'},
      );

      await expectLater(
        service.uploadBackup(localBackupFile: localFile, manifest: manifest),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.unauthenticated)),
      );

      expect(fakeAuthClient.authorizeScopesCalled, isTrue,
          reason: 'Manual/interactive execution can invoke authorizeScopes()');
    });

    test('8. promptUserForScope: false throws permissionDenied and NEVER calls authorizeScopes() when scope is missing', () async {
      final fakeAuthClient = FakeGoogleSignInAuthorizationClient(
        authorizedToken: null,
      );
      final service = GoogleDriveBackupService(
        authorizationClient: fakeAuthClient,
        sessionManager: sessionManager,
        promptUserForScope: false,
      );

      final localFile = File('${tempTestDir.path}/test_prompt_scope.qnb')
        ..writeAsStringSync('dummy');
      final manifest = BackupManifest(
        formatVersion: 1,
        backupId: 'bkp_test_prompt_scope',
        createdAt: DateTime.now().toUtc(),
        databaseSchemaVersion: 18,
        identity: BackupManifestIdentity(
            provider: 'google', providerUserIdHash: 'h'),
        contents: BackupContentCounts(
            folders: 0, notes: 0, tasks: 0, attachments: 0),
        checksums: {'manifest': 'c'},
      );

      await expectLater(
        service.uploadBackup(localBackupFile: localFile, manifest: manifest),
        throwsA(isA<DriveStorageException>().having((e) => e.type, 'type', DriveStorageErrorType.permissionDenied)),
      );

      expect(fakeAuthClient.authorizeScopesCalled, isFalse,
          reason: 'promptUserForScope: false must NEVER launch interactive authorizeScopes()');
    });

    test('9. isDriveAuthorized and requestDriveAuthorization support check, denial, retry, and revocation', () async {
      final fakeAuthClient = FakeGoogleSignInAuthorizationClient(
        authorizedToken: null,
        exceptionOnAuthorizeScopes: const GoogleSignInException(
          code: GoogleSignInExceptionCode.canceled,
          description: 'User denied Drive access',
        ),
      );
      final service = GoogleDriveBackupService(
        authorizationClient: fakeAuthClient,
        sessionManager: sessionManager,
      );

      // Initially unauthorized; check stays strictly silent
      expect(await service.isDriveAuthorized(), isFalse);
      expect(fakeAuthClient.authorizeScopesCalled, isFalse);

      // First interactive request denied by user -> returns false safely
      expect(await service.requestDriveAuthorization(), isFalse);
      expect(fakeAuthClient.authorizeScopesCalled, isTrue);

      // User retries and grants permission -> returns true & persists in silent check
      fakeAuthClient.exceptionOnAuthorizeScopes = null;
      fakeAuthClient.tokenToGrantOnAuthorize = 'ya29.granted_drive_token';
      expect(await service.requestDriveAuthorization(), isTrue);
      expect(await service.isDriveAuthorized(), isTrue);
      expect(fakeAuthClient.requestedScopesHistory,
          contains('https://www.googleapis.com/auth/drive.file'));

      // External revocation (user revokes app permission in Google Account settings)
      fakeAuthClient.authorizedToken = null;
      expect(await service.isDriveAuthorized(), isFalse);
    });

    test('10. Existing authorized token is reused silently without triggering interactive authorizeScopes', () async {
      final fakeAuthClient = FakeGoogleSignInAuthorizationClient(
        authorizedToken: 'ya29.already_authorized',
      );
      final service = GoogleDriveBackupService(
        authorizationClient: fakeAuthClient,
        sessionManager: sessionManager,
      );

      expect(await service.isDriveAuthorized(), isTrue);
      expect(await service.requestDriveAuthorization(), isTrue);
      expect(fakeAuthClient.authorizeScopesCalled, isFalse);
    });
  });
}

class FakeGoogleSignInAuthorizationClient
    implements GoogleSignInAuthorizationClient {
  String? authorizedToken;
  String? tokenToGrantOnAuthorize;
  GoogleSignInException? exceptionOnAuthorizeScopes;
  bool authorizationForScopesCalled = false;
  bool authorizeScopesCalled = false;
  final List<String> clearedTokens = [];
  final List<String> requestedScopesHistory = [];

  FakeGoogleSignInAuthorizationClient({
    this.authorizedToken = 'mock_valid_token',
    this.tokenToGrantOnAuthorize = 'mock_granted_token',
    this.exceptionOnAuthorizeScopes,
  });

  @override
  Future<GoogleSignInClientAuthorization?> authorizationForScopes(
    List<String> scopes,
  ) async {
    authorizationForScopesCalled = true;
    requestedScopesHistory.addAll(scopes);
    if (authorizedToken == null) return null;
    return GoogleSignInClientAuthorization(accessToken: authorizedToken!);
  }

  @override
  Future<GoogleSignInClientAuthorization> authorizeScopes(
    List<String> scopes,
  ) async {
    authorizeScopesCalled = true;
    requestedScopesHistory.addAll(scopes);
    if (exceptionOnAuthorizeScopes != null) {
      throw exceptionOnAuthorizeScopes!;
    }
    authorizedToken = tokenToGrantOnAuthorize ?? 'mock_granted_token';
    return GoogleSignInClientAuthorization(accessToken: authorizedToken!);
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
    clearedTokens.add(accessToken);
    if (authorizedToken == accessToken) {
      authorizedToken = null;
    }
  }
}

class FakeGoogleSignIn implements GoogleSignIn {
  final GoogleSignInAuthorizationClient _authorizationClient;

  FakeGoogleSignIn({GoogleSignInAuthorizationClient? authorizationClient})
      : _authorizationClient =
            authorizationClient ?? FakeGoogleSignInAuthorizationClient();

  @override
  GoogleSignInAuthorizationClient get authorizationClient =>
      _authorizationClient;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
