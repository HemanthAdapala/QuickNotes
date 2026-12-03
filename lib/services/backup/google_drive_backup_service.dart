import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:google_sign_in/google_sign_in.dart';

import '../../models/session_type.dart';
import '../../repositories/user_identity_repository.dart';
import '../authentication_service.dart';
import '../database_service.dart';
import '../session_manager.dart';
import 'backup_format.dart';
import 'backup_integrity.dart';
import 'backup_manifest.dart';
import 'backup_storage_adapter.dart';
import 'drive_storage_exception.dart';
import 'remote_backup_metadata.dart';
import 'zip_decoder.dart';

typedef AccessTokenProvider = Future<String?> Function();

/// Structured classification for silent Drive authorization checks.
enum DriveAuthCheckStatus {
  authorized,
  reauthRequired,
  transientFailure,
}

/// Outcome of [GoogleDriveBackupService.checkDriveAuthorizationStatus].
class DriveAuthCheckResult {
  final DriveAuthCheckStatus status;
  final String? message;

  const DriveAuthCheckResult({
    required this.status,
    this.message,
  });

  bool get isAuthorized => status == DriveAuthCheckStatus.authorized;
  bool get isReauthRequired => status == DriveAuthCheckStatus.reauthRequired;
  bool get isTransientFailure =>
      status == DriveAuthCheckStatus.transientFailure;
}

/// GoogleDriveBackupService — Concrete implementation of BackupStorageAdapter for Google Drive REST API v3.
///
/// Features & Decoupling Standards:
/// 1. LEAST PRIVILEGE: Uses `https://www.googleapis.com/auth/drive.file` scope only.
/// 2. USER-VISIBLE FOLDER: Stores backups in `Google Drive/Quick Notes/Backups/`.
/// 3. EPHEMERAL TOKENS: Credentials/tokens are NEVER stored or logged.
/// 4. MULTIPART STREAMING UPLOAD & STREAMING DOWNLOAD: Efficient payload transport with .tmp staging.
/// 5. IDENTITY ISOLATION: Remote backups filtered by providerUserIdHash.
/// 6. CHECKSUM VERIFICATION: SHA-256 computed on upload and verified on download before completion.
/// 7. BOUNDED RETRIES & 401 REFRESH: Exponential backoff for 5xx/429 with single silent auth refresh on 401.
class GoogleDriveBackupService implements BackupStorageAdapter {
  final GoogleSignIn _googleSignIn;
  final GoogleSignInAuthorizationClient? _customAuthorizationClient;
  final GoogleSignInAccount? Function()? _accountProvider;
  final Future<void> Function()? _initializeAuth;
  final HttpClient _httpClient;
  final bool _customHttpClientProvided;
  final SessionManager _sessionManager;
  final AccessTokenProvider? _customTokenProvider;
  final String? _expectedGoogleUserId;
  final String? _expectedGoogleEmail;
  final UserIdentityRepository? _userIdentityRepository;
  final bool? _verifyDriveAccountIdentity;
  final BinaryMessenger? _binaryMessenger;
  final String? defaultBackupType;
  final bool nonInteractive;
  final bool promptUserForScope;
  final Duration _requestTimeout;
  final Duration _transferTimeout;
  bool? _scopedNonInteractive;
  String? _lastAccessToken;
  String? _verifiedAccessToken;

  bool get isNonInteractive => _scopedNonInteractive ?? nonInteractive;

  static const Duration defaultConnectionTimeout = Duration(seconds: 15);
  static const Duration defaultRequestTimeout = Duration(seconds: 30);
  static const Duration defaultTransferTimeout = Duration(minutes: 2);

  static const String _driveApiHost = 'www.googleapis.com';
  static const String _driveScope =
      'https://www.googleapis.com/auth/drive.file';

  GoogleDriveBackupService({
    GoogleSignIn? googleSignIn,
    GoogleSignInAuthorizationClient? authorizationClient,
    GoogleSignInAccount? Function()? accountProvider,
    Future<void> Function()? initializeAuth,
    HttpClient? httpClient,
    SessionManager? sessionManager,
    AccessTokenProvider? customTokenProvider,
    String? expectedGoogleUserId,
    String? expectedGoogleEmail,
    UserIdentityRepository? userIdentityRepository,
    bool? verifyDriveAccountIdentity,
    BinaryMessenger? binaryMessenger,
    this.defaultBackupType,
    this.nonInteractive = false,
    this.promptUserForScope = true,
    Duration? connectionTimeout,
    Duration? requestTimeout,
    Duration? transferTimeout,
  })  : _googleSignIn = googleSignIn ?? GoogleSignIn.instance,
        _customAuthorizationClient = authorizationClient,
        _accountProvider = accountProvider,
        _initializeAuth = initializeAuth,
        _customHttpClientProvided = httpClient != null,
        _httpClient = httpClient ??
            (HttpClient()
              ..connectionTimeout =
                  connectionTimeout ?? defaultConnectionTimeout),
        _sessionManager = sessionManager ?? SessionManager(),
        _customTokenProvider = customTokenProvider,
        _expectedGoogleUserId = expectedGoogleUserId,
        _expectedGoogleEmail = expectedGoogleEmail,
        _userIdentityRepository = userIdentityRepository,
        _verifyDriveAccountIdentity = verifyDriveAccountIdentity,
        _binaryMessenger = binaryMessenger,
        _requestTimeout = requestTimeout ?? defaultRequestTimeout,
        _transferTimeout = transferTimeout ?? defaultTransferTimeout;

  bool _hasValidGoogleSession() {
    if (!_sessionManager.isInitialized) return true;
    return _sessionManager.isLoggedIn &&
        _sessionManager.activeSessionType == SessionType.google;
  }

  bool get _isProductionEnvironment =>
      !_customHttpClientProvided &&
      _customAuthorizationClient == null &&
      _customTokenProvider == null &&
      identical(_googleSignIn, GoogleSignIn.instance);

  bool get _shouldCheckLocalUserIdentity {
    if (_userIdentityRepository != null) return true;
    if (_verifyDriveAccountIdentity == false) return false;
    return _isProductionEnvironment && _sessionManager.isInitialized;
  }

  bool get _shouldVerifyDriveAccountIdentity =>
      _verifyDriveAccountIdentity ?? _isProductionEnvironment;

  Future<({String? userId, String? email})> _resolveExpectedIdentity({
    bool requireForHeadless = false,
  }) async {
    var userId = _expectedGoogleUserId?.trim();
    var email = _expectedGoogleEmail?.trim();

    if (_shouldCheckLocalUserIdentity) {
      final activeUserId = _sessionManager.activeUserId?.trim();
      if (activeUserId == null || activeUserId.isEmpty) {
        throw const DriveStorageException(
          type: DriveStorageErrorType.unauthenticated,
          message:
              'No active Quick Notes session found for Google Drive access.',
        );
      }

      final repo = _userIdentityRepository ?? SqliteUserIdentityRepository();
      final user = await repo.findUserById(activeUserId);
      if (user == null) {
        throw const DriveStorageException(
          type: DriveStorageErrorType.unauthenticated,
          message:
              'Active Quick Notes user no longer exists in local database.',
        );
      }

      final identity = await repo.findIdentityForUser(activeUserId, 'google');
      if (identity == null ||
          identity.providerUserId.trim().isEmpty ||
          identity.email == null ||
          identity.email!.trim().isEmpty) {
        throw const DriveStorageException(
          type: DriveStorageErrorType.unauthenticated,
          message: 'Active Quick Notes user has no bound Google identity.',
        );
      }

      final dbGoogleId = identity.providerUserId.trim();
      final dbGoogleEmail = identity.email!.trim();

      if (userId != null && userId.isNotEmpty && userId != dbGoogleId) {
        throw const DriveStorageException(
          type: DriveStorageErrorType.unauthenticated,
          message:
              'Expected Google user ID conflicts with local SQLite identity.',
        );
      }
      if (email != null &&
          email.isNotEmpty &&
          email.toLowerCase() != dbGoogleEmail.toLowerCase()) {
        throw const DriveStorageException(
          type: DriveStorageErrorType.unauthenticated,
          message:
              'Expected Google email conflicts with local SQLite identity.',
        );
      }

      userId = dbGoogleId;
      email = dbGoogleEmail;
    }

    if (requireForHeadless && (email == null || email.isEmpty)) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message:
            'Bound Google email is required before accessing Google Drive.',
      );
    }

    return (userId: userId, email: email);
  }

  GoogleSignInAccount? _resolveInMemoryAccount() {
    if (_accountProvider != null) {
      return _accountProvider!();
    }
    if (identical(_googleSignIn, GoogleSignIn.instance)) {
      return AuthenticationService().currentAccount;
    }
    return null;
  }

  Future<GoogleSignInAuthorizationClient> _resolveAuthorizationClient({
    required ({String? userId, String? email}) expectedIdentity,
  }) async {
    if (_initializeAuth != null) {
      await _initializeAuth!();
    } else if (_customAuthorizationClient == null &&
        _accountProvider == null &&
        _binaryMessenger == null &&
        identical(_googleSignIn, GoogleSignIn.instance)) {
      await AuthenticationService().ensureInitialized();
    }

    final account = _resolveInMemoryAccount();
    if (account != null) {
      final expectedId = expectedIdentity.userId;
      if (expectedId != null &&
          expectedId.isNotEmpty &&
          account.id.trim() != expectedId) {
        throw const DriveStorageException(
          type: DriveStorageErrorType.unauthenticated,
          message:
              'Signed-in Google account ID does not match active Quick Notes identity.',
        );
      }
      final expectedEmail = expectedIdentity.email;
      if (expectedEmail != null &&
          expectedEmail.isNotEmpty &&
          account.email.trim().toLowerCase() != expectedEmail.toLowerCase()) {
        throw const DriveStorageException(
          type: DriveStorageErrorType.unauthenticated,
          message:
              'Signed-in Google account email does not match active Quick Notes identity.',
        );
      }
    }

    if (_customAuthorizationClient != null) {
      return _customAuthorizationClient!;
    }
    if (account != null) {
      return account.authorizationClient;
    }

    // In real GoogleSignIn / headless mode (e.g. Android WorkManager after
    // process death), NEVER fall back to unscoped GoogleSignIn.instance
    // authorizationClient because it sends accountEmail == null to Android.
    final enforceStrictPinning =
        identical(_googleSignIn, GoogleSignIn.instance) ||
            _accountProvider != null ||
            _verifyDriveAccountIdentity == true;
    if (enforceStrictPinning) {
      final pinnedEmail = expectedIdentity.email?.trim() ?? '';
      if (pinnedEmail.isEmpty) {
        throw const DriveStorageException(
          type: DriveStorageErrorType.unauthenticated,
          message:
              'Cannot authorize Google Drive in background without an email-pinned Google identity.',
        );
      }
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        return _AndroidAccountPinnedAuthorizationClient(
          accountEmail: pinnedEmail,
          binaryMessenger: _binaryMessenger,
        );
      }
      throw const DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message:
            'Google Drive authorization is unavailable without an active Google account session on this platform.',
      );
    }

    return _googleSignIn.authorizationClient;
  }

  /// Checks non-interactively whether Google Drive authorization is valid and
  /// classifies failures between missing consent/identity vs transient network
  /// or Google SDK errors.
  Future<DriveAuthCheckResult> checkDriveAuthorizationStatus() async {
    if (!_hasValidGoogleSession()) {
      return const DriveAuthCheckResult(
        status: DriveAuthCheckStatus.reauthRequired,
        message: 'No active Google session exists.',
      );
    }

    try {
      final expectedIdentity = await _resolveExpectedIdentity();
      if (_customTokenProvider != null) {
        final token = await _customTokenProvider!();
        if (token != null && token.isNotEmpty) {
          return const DriveAuthCheckResult(
            status: DriveAuthCheckStatus.authorized,
          );
        }
        return const DriveAuthCheckResult(
          status: DriveAuthCheckStatus.reauthRequired,
          message: 'Google Drive access token is unavailable.',
        );
      }

      final authClient = await _resolveAuthorizationClient(
        expectedIdentity: expectedIdentity,
      );
      final authz = await authClient.authorizationForScopes(
        const [_driveScope],
      );
      if (authz != null && authz.accessToken.isNotEmpty) {
        _lastAccessToken = authz.accessToken;
        return const DriveAuthCheckResult(
          status: DriveAuthCheckStatus.authorized,
        );
      }
      return const DriveAuthCheckResult(
        status: DriveAuthCheckStatus.reauthRequired,
        message:
            'Google Drive authorization is missing, expired, or requires user interaction.',
      );
    } catch (e) {
      final mapped = _mapAuthOrScopeException(e);
      if (_isTransientAuthErrorType(mapped.type)) {
        return DriveAuthCheckResult(
          status: DriveAuthCheckStatus.transientFailure,
          message: mapped.message,
        );
      }
      return DriveAuthCheckResult(
        status: DriveAuthCheckStatus.reauthRequired,
        message: mapped.message,
      );
    }
  }

  static bool _isTransientAuthErrorType(DriveStorageErrorType type) {
    return type == DriveStorageErrorType.networkUnavailable ||
        type == DriveStorageErrorType.quotaExceeded;
  }

  /// Checks non-interactively whether Google Drive authorization has already
  /// been granted without displaying consent UI.
  Future<bool> isDriveAuthorized() async {
    final result = await checkDriveAuthorizationStatus();
    return result.isAuthorized;
  }

  /// Explicitly requests Google Drive authorization (`drive.file`) via
  /// `authorizationClient` when initiated by a user-facing Drive action.
  Future<bool> requestDriveAuthorization() async {
    if (!_hasValidGoogleSession()) return false;
    try {
      final expectedIdentity = await _resolveExpectedIdentity();
      final authClient = await _resolveAuthorizationClient(
        expectedIdentity: expectedIdentity,
      );
      final existing = await authClient.authorizationForScopes(
        const [_driveScope],
      );
      if (existing != null && existing.accessToken.isNotEmpty) {
        _lastAccessToken = existing.accessToken;
        return true;
      }
      if (isNonInteractive || !promptUserForScope) {
        return false;
      }
      final granted = await authClient.authorizeScopes(const [_driveScope]);
      if (granted.accessToken.isEmpty) {
        return false;
      }
      _lastAccessToken = granted.accessToken;
      return true;
    } catch (_) {
      return false;
    }
  }

  // ── 1. Upload Backup ──────────────────────────────────────────────────────
  @override
  Future<RemoteBackupMetadata> uploadBackup({
    required File localBackupFile,
    required BackupManifest manifest,
    String? backupType,
    bool? nonInteractive,
  }) async {
    _scopedNonInteractive = nonInteractive;
    try {
      if (!localBackupFile.existsSync()) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.uploadFailed,
        message: 'Specified local backup file does not exist on disk',
      );
    }
    if (!localBackupFile.path.endsWith('.qnb')) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.uploadFailed,
        message: 'Invalid backup file extension (must be .qnb)',
      );
    }

    if (manifest.identity.providerUserIdHash.trim().isEmpty) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.uploadFailed,
        message: 'Cannot upload backup with empty providerUserIdHash',
      );
    }

    if (!manifest.isLegacyHashFormat && !manifest.isStandardSha256) {
      throw DriveStorageException(
        type: DriveStorageErrorType.uploadFailed,
        message:
            'Unsupported backup manifest hashAlgorithm: ${manifest.hashAlgorithm}',
      );
    }

    final effectiveBackupType = backupType ?? defaultBackupType;
    final localBytes = localBackupFile.readAsBytesSync();
    final actualSha256 = BackupIntegrity.hashBytesForAlgorithm(
      localBytes,
      useLegacyPreP04: manifest.isLegacyHashFormat,
    );

    final folderId = await _resolveBackupsFolderId();
    final fileName =
        'quick_notes_backup_${_formatTimestamp(manifest.createdAt)}.qnb';

    final appProps = {
      'appVersion': manifest.appVersion,
      'attachmentCount': '${manifest.contents.attachments}',
      'backupId': manifest.backupId,
      'createdAt': manifest.createdAt.toUtc().toIso8601String(),
      'databaseSchemaVersion': '${manifest.databaseSchemaVersion}',
      'folderCount': '${manifest.contents.folders}',
      'formatVersion': '${manifest.formatVersion}',
      if (manifest.hashAlgorithm != null)
        'hashAlgorithm': manifest.hashAlgorithm!,
      'noteCount': '${manifest.contents.notes}',
      'providerUserIdHash': manifest.identity.providerUserIdHash,
      'sha256Checksum': actualSha256,
      'taskCount': '${manifest.contents.tasks}',
      if (effectiveBackupType != null) 'backupType': effectiveBackupType,
    };

    final metadataJson = jsonEncode({
      'name': fileName,
      'parents': [folderId],
      'mimeType': 'application/octet-stream',
      'appProperties': appProps,
    });

    final boundary =
        '--------------------------QuickNotesBoundary${DateTime.now().millisecondsSinceEpoch}';
    final requestBodyBytes = <int>[];

    // Multipart Part 1: Metadata JSON
    requestBodyBytes.addAll(utf8.encode(
        '--$boundary\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n$metadataJson\r\n'));
    // Multipart Part 2: Media Binary Data
    requestBodyBytes.addAll(utf8.encode(
        '--$boundary\r\nContent-Type: application/octet-stream\r\n\r\n'));
    requestBodyBytes.addAll(localBytes);
    requestBodyBytes.addAll(utf8.encode('\r\n--$boundary--\r\n'));

    final responseMap = await _executeRequest(
      method: 'POST',
      uri: Uri.https(
          _driveApiHost, '/upload/drive/v3/files', {'uploadType': 'multipart'}),
      contentType: 'multipart/related; boundary=$boundary',
      bodyBytes: requestBodyBytes,
    );

    final fileId = responseMap['id'] as String? ?? '';
    if (fileId.isEmpty) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.uploadFailed,
        message: 'Google Drive response missing uploaded file ID',
      );
    }

    return RemoteBackupMetadata(
      remoteFileId: fileId,
      fileName: fileName,
      fileSizeBytes: localBytes.length,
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
      sha256Checksum: actualSha256,
      backupType: effectiveBackupType,
    );
    } finally {
      _scopedNonInteractive = null;
    }
  }

  // ── 2. List Backups ───────────────────────────────────────────────────────
  @override
  Future<List<RemoteBackupMetadata>> listBackups() async {
    final activeUserId = _sessionManager.activeUserId;
    if (activeUserId == null || activeUserId.trim().isEmpty) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message: 'No active session exists to perform listBackups',
      );
    }
    var currentProviderUserIdHash = BackupIntegrity.sha256String(activeUserId);
    var legacyProviderUserIdHash =
        BackupIntegrity.legacyPreP04Sha256String(activeUserId);
    try {
      final db = await DatabaseService.instance.database;
      final identityMaps = await db.query(
        'user_identities',
        where: 'userId = ?',
        whereArgs: [activeUserId],
        limit: 1,
      );
      if (identityMaps.isNotEmpty) {
        final pUserId = identityMaps.first['providerUserId'] as String? ?? '';
        if (pUserId.isNotEmpty) {
          currentProviderUserIdHash = BackupIntegrity.sha256String(pUserId);
          legacyProviderUserIdHash =
              BackupIntegrity.legacyPreP04Sha256String(pUserId);
        }
      }
    } catch (_) {}

    final fallbackActiveUserIdHash = BackupIntegrity.sha256String(activeUserId);
    final legacyFallbackUserIdHash =
        BackupIntegrity.legacyPreP04Sha256String(activeUserId);
    if (!BackupIntegrity.isValidSha256Hex(currentProviderUserIdHash) ||
        !BackupIntegrity.isValidSha256Hex(fallbackActiveUserIdHash)) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message: 'Invalid active identity hash for listBackups',
      );
    }

    final folderId = await _findBackupsFolderIdReadOnly();
    if (folderId == null) {
      return [];
    }

    final escapedFolderId = escapeDriveQueryLiteral(folderId);
    final query =
        "'$escapedFolderId' in parents and mimeType != 'application/vnd.google-apps.folder' and trashed = false";
    final rawFiles = <dynamic>[];
    String? pageToken;
    final seenPageTokens = <String>{};

    do {
      final uri = Uri.https(_driveApiHost, '/drive/v3/files', {
        'q': query,
        'fields':
            'nextPageToken,files(id,name,size,createdTime,modifiedTime,appProperties)',
        'orderBy': 'createdTime desc',
        if (pageToken != null && pageToken.isNotEmpty) 'pageToken': pageToken,
      });

      final responseMap = await _executeRequest(method: 'GET', uri: uri);
      final pageFiles = responseMap['files'] as List? ?? [];
      rawFiles.addAll(pageFiles);

      final nextToken = responseMap['nextPageToken'] as String?;
      if (nextToken == null ||
          nextToken.isEmpty ||
          !seenPageTokens.add(nextToken)) {
        pageToken = null;
      } else {
        pageToken = nextToken;
      }
    } while (pageToken != null);

    final results = <RemoteBackupMetadata>[];

    for (final raw in rawFiles) {
      if (raw is! Map) continue;
      final fileMap = Map<String, dynamic>.from(raw);
      final rawProps = fileMap['appProperties'];
      final appProps = <String, String>{};
      if (rawProps is Map) {
        rawProps.forEach((k, v) {
          if (k != null && v != null) {
            appProps[k.toString()] = v.toString();
          }
        });
      }

      final fileUserIdHash = (appProps['providerUserIdHash'] ?? '').trim();
      final fileHashAlgorithm = appProps['hashAlgorithm'];
      // Identity Isolation (Fail-Closed): Missing, empty, invalid, or mismatched providerUserIdHash MUST be rejected.
      if (!_matchesListedBackupIdentity(
        fileUserIdHash: fileUserIdHash,
        fileHashAlgorithm: fileHashAlgorithm,
        standardProviderUserIdHash: currentProviderUserIdHash,
        standardFallbackUserIdHash: fallbackActiveUserIdHash,
        legacyProviderUserIdHash: legacyProviderUserIdHash,
        legacyFallbackUserIdHash: legacyFallbackUserIdHash,
      )) {
        continue;
      }

      final fileId = fileMap['id'] as String? ?? '';
      final fileName = fileMap['name'] as String? ?? '';
      final size = int.tryParse(fileMap['size']?.toString() ?? '0') ?? 0;
      final createdStr = fileMap['createdTime'] as String? ??
          DateTime.now().toUtc().toIso8601String();
      final modStr = fileMap['modifiedTime'] as String?;

      results.add(RemoteBackupMetadata(
        remoteFileId: fileId,
        fileName: fileName,
        fileSizeBytes: size,
        createdAt: DateTime.parse(createdStr).toUtc(),
        modifiedAt: modStr != null ? DateTime.parse(modStr).toUtc() : null,
        backupId: appProps['backupId'] ?? '',
        formatVersion: int.tryParse(appProps['formatVersion'] ?? '1') ?? 1,
        databaseSchemaVersion:
            int.tryParse(appProps['databaseSchemaVersion'] ?? '18') ?? 18,
        appVersion:
            appProps['appVersion'] ?? BackupFormat.defaultAppVersion,
        noteCount: int.tryParse(appProps['noteCount'] ?? '0') ?? 0,
        folderCount: int.tryParse(appProps['folderCount'] ?? '0') ?? 0,
        taskCount: int.tryParse(appProps['taskCount'] ?? '0') ?? 0,
        attachmentCount: int.tryParse(appProps['attachmentCount'] ?? '0') ?? 0,
        providerUserIdHash: fileUserIdHash,
        sha256Checksum: appProps['sha256Checksum'] ?? '',
        backupType: appProps['backupType'],
      ));
    }

    results.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return results;
  }

  // ── 3. Download Backup ────────────────────────────────────────────────────
  @override
  Future<File> downloadBackup({
    required String remoteFileId,
    required File destinationLocalFile,
  }) async {
    if (remoteFileId.isEmpty) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.downloadFailed,
        message: 'Cannot download remote backup with empty file ID',
      );
    }

    final tmpFile = File('${destinationLocalFile.path}.tmp');
    if (tmpFile.existsSync()) tmpFile.deleteSync();

    try {
      // Fetch remote file metadata & integrity expectations strictly (fail closed)
      final metaUri = Uri.https(_driveApiHost, '/drive/v3/files/$remoteFileId',
          {'fields': 'size,appProperties'});
      final metaMap = await _executeRequest(
        method: 'GET',
        uri: metaUri,
        defaultFailureType: DriveStorageErrorType.downloadFailed,
      );

      final rawAppProps = metaMap['appProperties'];
      if (rawAppProps is! Map) {
        throw const DriveStorageException(
          type: DriveStorageErrorType.downloadFailed,
          message:
              'Remote backup metadata missing appProperties required for integrity verification',
        );
      }

      final appProps = <String, String>{};
      for (final entry in rawAppProps.entries) {
        final key = entry.key;
        final val = entry.value;
        if (key is! String || val is! String) {
          throw const DriveStorageException(
            type: DriveStorageErrorType.downloadFailed,
            message:
                'Remote backup metadata appProperties contains non-string entry',
          );
        }
        appProps[key] = val;
      }

      final expectedSha256 = appProps['sha256Checksum'];
      if (expectedSha256 == null || expectedSha256.isEmpty) {
        throw const DriveStorageException(
          type: DriveStorageErrorType.downloadFailed,
          message:
              'Remote backup metadata missing required sha256Checksum for integrity verification',
        );
      }

      final hasHashAlgorithmKey = appProps.containsKey('hashAlgorithm');
      final expectedHashAlgorithm = appProps['hashAlgorithm'];

      int? expectedDriveSize;
      if (metaMap.containsKey('size') && metaMap['size'] != null) {
        final rawSize = metaMap['size'];
        final parsedSize =
            rawSize is int ? rawSize : int.tryParse(rawSize.toString());
        if (parsedSize == null || parsedSize < 0) {
          throw const DriveStorageException(
            type: DriveStorageErrorType.downloadFailed,
            message: 'Remote backup metadata contains invalid size field',
          );
        }
        expectedDriveSize = parsedSize;
      }

      final mediaUri = Uri.https(
          _driveApiHost, '/drive/v3/files/$remoteFileId', {'alt': 'media'});
      final mediaBytes = await _executeRawRequest(
        method: 'GET',
        uri: mediaUri,
        defaultFailureType: DriveStorageErrorType.downloadFailed,
      );

      if (expectedDriveSize != null &&
          mediaBytes.length != expectedDriveSize) {
        throw DriveStorageException(
          type: DriveStorageErrorType.downloadFailed,
          message:
              'Downloaded cloud backup size mismatch (expected $expectedDriveSize bytes, received ${mediaBytes.length})',
        );
      }

      if (!tmpFile.parent.existsSync()) {
        tmpFile.parent.createSync(recursive: true);
      }
      tmpFile.writeAsBytesSync(mediaBytes, flush: true);

      // Verify SHA-256 checksum & algorithm contract strictly before promoting .tmp
      final checksumValid = _verifyDownloadedArchiveSha256(
        mediaBytes: mediaBytes,
        expectedSha256: expectedSha256,
        hasHashAlgorithmKey: hasHashAlgorithmKey,
        expectedHashAlgorithm: expectedHashAlgorithm,
      );
      if (!checksumValid) {
        if (tmpFile.existsSync()) tmpFile.deleteSync();
        throw const DriveStorageException(
          type: DriveStorageErrorType.downloadFailed,
          message: 'Downloaded cloud backup SHA-256 checksum mismatch',
        );
      }

      if (destinationLocalFile.existsSync()) destinationLocalFile.deleteSync();
      tmpFile.renameSync(destinationLocalFile.path);
      return destinationLocalFile;
    } catch (e) {
      if (tmpFile.existsSync()) tmpFile.deleteSync();
      if (e is DriveStorageException) rethrow;
      throw DriveStorageException(
        type: DriveStorageErrorType.downloadFailed,
        message: 'Download execution failed: ${e.toString()}',
      );
    }
  }

  // ── 4. Delete Backup ──────────────────────────────────────────────────────
  @override
  Future<void> deleteBackup(String remoteFileId) async {
    if (remoteFileId.isEmpty) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.backupNotFound,
        message: 'Cannot delete remote backup with empty file ID',
      );
    }

    final uri = Uri.https(_driveApiHost, '/drive/v3/files/$remoteFileId');
    await _executeRequest(method: 'DELETE', uri: uri);
  }

  // ── 5. Folder Discovery & Creation Strategy ───────────────────────────────
  Future<String?> _findBackupsFolderIdReadOnly() async {
    final rootFolderId = await _findFolderId(
        folderName: 'Quick Notes', parentFolderId: 'root');
    if (rootFolderId == null) return null;
    return await _findFolderId(
        folderName: 'Backups', parentFolderId: rootFolderId);
  }

  Future<String> _resolveBackupsFolderId() async {
    final rootFolderId = await _findOrCreateFolder(
        folderName: 'Quick Notes', parentFolderId: 'root');
    return await _findOrCreateFolder(
        folderName: 'Backups', parentFolderId: rootFolderId);
  }

  /// Escapes backslash (`\`) and single-quote (`'`) characters for Drive v3 `q` literals.
  @visibleForTesting
  static String escapeDriveQueryLiteral(String value) {
    return value.replaceAll(r'\', r'\\').replaceAll("'", r"\'");
  }

  Future<String?> _findFolderId(
      {required String folderName, required String parentFolderId}) async {
    final escapedName = escapeDriveQueryLiteral(folderName);
    final escapedParentId = escapeDriveQueryLiteral(parentFolderId);
    final query =
        "name = '$escapedName' and '$escapedParentId' in parents and mimeType = 'application/vnd.google-apps.folder' and trashed = false";
    final searchUri = Uri.https(_driveApiHost, '/drive/v3/files', {
      'q': query,
      'fields': 'files(id,name,createdTime,modifiedTime)',
      'orderBy': 'createdTime asc',
    });

    final searchMap = await _executeRequest(method: 'GET', uri: searchUri);
    final files = searchMap['files'] as List? ?? [];

    return _selectDeterministicFolderId(files);
  }

  static String? _selectDeterministicFolderId(List files) {
    final candidates = <({String id, DateTime? createdAt})>[];
    for (final raw in files) {
      if (raw is! Map) continue;
      final id = raw['id'] as String?;
      if (id == null || id.isEmpty) continue;
      final rawCreated = raw['createdTime'] as String?;
      DateTime? createdAt;
      if (rawCreated != null && rawCreated.isNotEmpty) {
        createdAt = DateTime.tryParse(rawCreated)?.toUtc();
      }
      candidates.add((id: id, createdAt: createdAt));
    }
    if (candidates.isEmpty) return null;

    candidates.sort((a, b) {
      final aTime = a.createdAt;
      final bTime = b.createdAt;
      if (aTime != null && bTime != null) {
        final cmp = aTime.compareTo(bTime);
        if (cmp != 0) return cmp;
      } else if (aTime != null && bTime == null) {
        return -1;
      } else if (aTime == null && bTime != null) {
        return 1;
      }
      return a.id.compareTo(b.id);
    });

    return candidates.first.id;
  }

  Future<String> _findOrCreateFolder(
      {required String folderName, required String parentFolderId}) async {
    final existingId = await _findFolderId(
      folderName: folderName,
      parentFolderId: parentFolderId,
    );
    if (existingId != null && existingId.isNotEmpty) {
      return existingId;
    }

    final createUri = Uri.https(_driveApiHost, '/drive/v3/files');
    final createBody = jsonEncode({
      'name': folderName,
      'mimeType': 'application/vnd.google-apps.folder',
      'parents': [parentFolderId],
    });

    final createMap = await _executeRequest(
      method: 'POST',
      uri: createUri,
      contentType: 'application/json; charset=UTF-8',
      bodyBytes: utf8.encode(createBody),
    );

    final newId = createMap['id'] as String? ?? '';
    if (newId.isEmpty) {
      throw DriveStorageException(
        type: DriveStorageErrorType.uploadFailed,
        message: 'Failed to create Google Drive folder "$folderName"',
      );
    }
    return newId;
  }

  // ── 6. Token Retrieval & Bounded Retry Handler ────────────────────────────
  Future<String> _getFreshAccessToken({bool forceRefresh = false}) async {
    if (_customTokenProvider != null) {
      final customToken = await _customTokenProvider!();
      if (customToken != null && customToken.isNotEmpty) return customToken;
    }

    if (!_hasValidGoogleSession()) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message: 'Google account sign-in is required before accessing Google Drive.',
      );
    }

    try {
      final expectedIdentity = await _resolveExpectedIdentity();
      final authClient = await _resolveAuthorizationClient(
        expectedIdentity: expectedIdentity,
      );
      if (forceRefresh &&
          _lastAccessToken != null &&
          _lastAccessToken!.isNotEmpty) {
        try {
          await authClient.clearAuthorizationToken(
            accessToken: _lastAccessToken!,
          );
        } catch (_) {}
        _lastAccessToken = null;
        _verifiedAccessToken = null;
      }

      // 1. Silent non-interactive authorization check via v7 authorizationClient
      var authz = await authClient.authorizationForScopes(
        const [_driveScope],
      );

      // 2. Interactive consent only when foreground user-initiated action permits it
      if (authz == null || authz.accessToken.isEmpty) {
        if (isNonInteractive || !promptUserForScope) {
          throw DriveStorageException(
            type: DriveStorageErrorType.permissionDenied,
            message: isNonInteractive
                ? 'Google Drive permission scope is missing in background mode.'
                : 'Google Drive permission scope has not been granted yet',
          );
        }
        authz = await authClient.authorizeScopes(const [_driveScope]);
      }

      final token = authz.accessToken;
      if (token.isEmpty) {
        throw const DriveStorageException(
          type: DriveStorageErrorType.permissionDenied,
          message: 'Google Drive permission scope was not granted by user',
        );
      }
      _lastAccessToken = token;
      return token;
    } catch (e) {
      throw _mapAuthOrScopeException(e);
    }
  }

  static DriveStorageException _mapAuthOrScopeException(Object e) {
    if (e is DriveStorageException) return e;
    if (e is SocketException || e is TimeoutException) {
      return DriveStorageException(
        type: DriveStorageErrorType.networkUnavailable,
        message: 'Google authentication network error: ${e.toString()}',
      );
    }
    if (e is GoogleSignInException) {
      final desc = e.description ?? '';
      final lower = desc.toLowerCase();
      if (e.code == GoogleSignInExceptionCode.canceled) {
        return const DriveStorageException(
          type: DriveStorageErrorType.permissionDenied,
          message: 'Google Drive permission scope was not granted by user',
        );
      }
      if (e.code == GoogleSignInExceptionCode.uiUnavailable) {
        return const DriveStorageException(
          type: DriveStorageErrorType.permissionDenied,
          message: 'Google Drive authorization requires user interaction.',
        );
      }
      if (e.code == GoogleSignInExceptionCode.userMismatch ||
          desc.contains('SIGN_IN_REQUIRED') ||
          desc.contains('4:') ||
          lower.contains('no account') ||
          lower.contains('not signed in')) {
        return DriveStorageException(
          type: DriveStorageErrorType.unauthenticated,
          message: 'Google account authentication is required: $desc',
        );
      }
      if (e.code == GoogleSignInExceptionCode.interrupted ||
          lower.contains('network') ||
          lower.contains('timeout') ||
          lower.contains('temporarily unavailable') ||
          lower.contains('connection') ||
          desc.contains('NETWORK_ERROR') ||
          desc.contains('INTERNAL_ERROR') ||
          desc.contains('7:') ||
          desc.contains('8:') ||
          desc.contains('15:') ||
          desc.contains('20:')) {
        return DriveStorageException(
          type: DriveStorageErrorType.networkUnavailable,
          message:
              'Google Drive authorization network error: ${desc.isNotEmpty ? desc : e.code.name}',
        );
      }
      if (e.code == GoogleSignInExceptionCode.clientConfigurationError ||
          e.code == GoogleSignInExceptionCode.providerConfigurationError) {
        return DriveStorageException(
          type: DriveStorageErrorType.permissionDenied,
          message:
              'Google Drive authorization configuration error: ${desc.isNotEmpty ? desc : e.code.name}',
        );
      }
      if (lower.contains('cancel') ||
          lower.contains('denied') ||
          lower.contains('access_denied') ||
          lower.contains('permission') ||
          lower.contains('scope') ||
          desc.contains('16:') ||
          desc.contains('Platform returned null unexpectedly')) {
        return DriveStorageException(
          type: DriveStorageErrorType.permissionDenied,
          message: 'Google Drive permission check failed: $desc',
        );
      }
      return DriveStorageException(
        type: DriveStorageErrorType.permissionDenied,
        message:
            'Google Drive authorization failed: ${desc.isNotEmpty ? desc : e.code.name}',
      );
    }
    if (e is PlatformException) {
      final code = e.code.toLowerCase();
      final msg = e.message ?? '';
      if (code.contains('network') ||
          msg.contains('NETWORK_ERROR') ||
          msg.contains('7:') ||
          msg.contains('SocketException')) {
        return DriveStorageException(
          type: DriveStorageErrorType.networkUnavailable,
          message: 'Google authentication network error: ${e.message ?? e.code}',
        );
      }
      if (code.contains('access_denied') ||
          code.contains('permission') ||
          code.contains('scope') ||
          msg.contains('access_denied')) {
        return DriveStorageException(
          type: DriveStorageErrorType.permissionDenied,
          message: 'Google Drive permission check failed: ${e.message ?? e.code}',
        );
      }
    }
    return DriveStorageException(
      type: DriveStorageErrorType.unauthenticated,
      message: 'Google authentication error: ${e.toString()}',
    );
  }

  Future<String> _verifyDriveTokenIdentity(String candidateToken) async {
    final expectedIdentity = await _resolveExpectedIdentity(
      requireForHeadless: true,
    );
    final expectedEmail = expectedIdentity.email!.trim().toLowerCase();

    final aboutMap = await _executeRequest(
      method: 'GET',
      uri: Uri.https(
        _driveApiHost,
        '/drive/v3/about',
        const {'fields': 'user(emailAddress,permissionId)'},
      ),
      defaultFailureType: DriveStorageErrorType.unauthenticated,
      skipIdentityVerification: true,
      initialToken: candidateToken,
    );

    final verifiedToken = _lastAccessToken ?? candidateToken;
    final userRaw = aboutMap['user'];
    final tokenEmail = userRaw is Map
        ? (userRaw['emailAddress']?.toString().trim() ?? '')
        : '';

    if (tokenEmail.isEmpty || tokenEmail.toLowerCase() != expectedEmail) {
      _lastAccessToken = null;
      _verifiedAccessToken = null;
      if (verifiedToken.isNotEmpty && _customTokenProvider == null) {
        try {
          final authClient = await _resolveAuthorizationClient(
            expectedIdentity: expectedIdentity,
          );
          await authClient.clearAuthorizationToken(accessToken: verifiedToken);
        } catch (_) {}
      }
      throw const DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message:
            'Google Drive access token belongs to a different account than the active Quick Notes identity.',
      );
    }

    _verifiedAccessToken = verifiedToken;
    return verifiedToken;
  }

  Future<Map<String, dynamic>> _executeRequest({
    required String method,
    required Uri uri,
    String? contentType,
    List<int>? bodyBytes,
    DriveStorageErrorType defaultFailureType =
        DriveStorageErrorType.uploadFailed,
    bool skipIdentityVerification = false,
    String? initialToken,
  }) async {
    final responseBytes = await _executeRawRequest(
      method: method,
      uri: uri,
      contentType: contentType,
      bodyBytes: bodyBytes,
      defaultFailureType: defaultFailureType,
      skipIdentityVerification: skipIdentityVerification,
      initialToken: initialToken,
    );

    if (responseBytes.isEmpty) return {};
    final str = utf8.decode(responseBytes);
    if (str.trim().isEmpty) return {};
    return jsonDecode(str) as Map<String, dynamic>;
  }

  Future<List<int>> _executeRawRequest({
    required String method,
    required Uri uri,
    String? contentType,
    List<int>? bodyBytes,
    DriveStorageErrorType defaultFailureType =
        DriveStorageErrorType.uploadFailed,
    bool skipIdentityVerification = false,
    String? initialToken,
  }) async {
    int maxAttempts = 3;
    bool attemptedAuthRefresh = false;

    for (int attempt = 1; attempt <= maxAttempts; attempt++) {
      HttpClientRequest? activeRequest;
      try {
        final reusableInitial =
            (!attemptedAuthRefresh && attempt == 1) ? initialToken : null;
        var token = reusableInitial ??
            await _getFreshAccessToken(forceRefresh: attemptedAuthRefresh);
        _lastAccessToken = token;

        if (_shouldVerifyDriveAccountIdentity &&
            !skipIdentityVerification &&
            _verifiedAccessToken != token) {
          token = await _verifyDriveTokenIdentity(token);
        }

        activeRequest =
            await _httpClient.openUrl(method, uri).timeout(_requestTimeout);
        activeRequest.headers.set('Authorization', 'Bearer $token');
        if (contentType != null) {
          activeRequest.headers.set('Content-Type', contentType);
        }

        final hasBody = bodyBytes != null && bodyBytes.isNotEmpty;
        if (hasBody) {
          activeRequest.contentLength = bodyBytes.length;
          activeRequest.add(bodyBytes);
        }

        final response = await activeRequest
            .close()
            .timeout(hasBody ? _transferTimeout : _requestTimeout);
        final statusCode = response.statusCode;

        final responseData = await response
            .fold<List<int>>([], (p, e) => p..addAll(e))
            .timeout(_transferTimeout);

        if (statusCode == HttpStatus.partialContent) {
          throw DriveStorageException(
            type: defaultFailureType,
            message:
                'Google Drive returned unexpected partial content (HTTP 206)',
          );
        }

        if (statusCode >= 200 && statusCode < 300) {
          if (response.headers.value(HttpHeaders.contentRangeHeader) != null) {
            throw DriveStorageException(
              type: defaultFailureType,
              message:
                  'Google Drive returned unexpected partial Content-Range response',
            );
          }

          final rawContentLengthHeader =
              response.headers.value(HttpHeaders.contentLengthHeader)?.trim();
          int? declaredContentLength;
          if (rawContentLengthHeader != null &&
              rawContentLengthHeader.isNotEmpty) {
            declaredContentLength = int.tryParse(rawContentLengthHeader);
            if (declaredContentLength == null || declaredContentLength < 0) {
              throw DriveStorageException(
                type: defaultFailureType,
                message:
                    'Google Drive HTTP response contained invalid Content-Length header "$rawContentLengthHeader"',
              );
            }
          }

          final contentEncoding = response.headers
              .value(HttpHeaders.contentEncodingHeader)
              ?.toLowerCase();
          final isIdentityEncoding = contentEncoding == null ||
              contentEncoding.isEmpty ||
              contentEncoding == 'identity';
          if (isIdentityEncoding &&
              declaredContentLength != null &&
              responseData.length != declaredContentLength) {
            throw DriveStorageException(
              type: defaultFailureType,
              message:
                  'Google Drive response truncated: expected $declaredContentLength bytes, received ${responseData.length}',
            );
          }

          return responseData;
        }

        // Handle 401 Unauthorized by clearing stale OAuth cache and refreshing once.
        // HTTP 403 MUST NOT enter an auth retry loop; it proceeds straight to permissionDenied.
        if (statusCode == 401 && !attemptedAuthRefresh) {
          attemptedAuthRefresh = true;
          if (_customTokenProvider == null) {
            try {
              final expectedIdentity = await _resolveExpectedIdentity();
              final authClient = await _resolveAuthorizationClient(
                expectedIdentity: expectedIdentity,
              );
              if (_lastAccessToken != null && _lastAccessToken!.isNotEmpty) {
                try {
                  await authClient.clearAuthorizationToken(
                    accessToken: _lastAccessToken!,
                  );
                } catch (_) {}
              }
              _lastAccessToken = null;
              _verifiedAccessToken = null;

              if (isNonInteractive || !promptUserForScope) {
                // In non-interactive mode or when scope prompting is disabled, attempt silent token refresh without invoking interactive consent UI
                final refreshed = await authClient.authorizationForScopes(
                  const [_driveScope],
                );
                if (refreshed != null && refreshed.accessToken.isNotEmpty) {
                  _lastAccessToken = refreshed.accessToken;
                  continue; // Retry once with freshly renewed silent token
                }
              } else {
                // Clear cache already executed above; retry once via _getFreshAccessToken(forceRefresh: true)
                continue;
              }
            } catch (_) {}
          }

          if (isNonInteractive || !promptUserForScope) {
            throw DriveStorageException(
              type: DriveStorageErrorType.unauthenticated,
              message: isNonInteractive
                  ? 'Google Drive authentication token expired and could not be refreshed silently in background mode.'
                  : 'Google Drive authorization is missing or expired.',
            );
          } else {
            continue;
          }
        }

        if (statusCode == 404) {
          throw const DriveStorageException(
            type: DriveStorageErrorType.backupNotFound,
            message: 'Target Google Drive resource was not found (404)',
          );
        }

        if (statusCode == 403) {
          final errDetail =
              responseData.isNotEmpty ? utf8.decode(responseData) : '';
          debugPrint('GOOGLE DRIVE REST API 403 RESPONSE: $errDetail');
          throw DriveStorageException(
            type: DriveStorageErrorType.permissionDenied,
            message: 'Google Drive permission denied (403): $errDetail',
          );
        }

        // Retryable 5xx / 429 status codes
        if ((statusCode >= 500 && statusCode < 600) || statusCode == 429) {
          if (attempt < maxAttempts) {
            int backoffMs = _getBackoffMs(attempt, response.headers);
            await Future.delayed(Duration(milliseconds: backoffMs));
            continue;
          }
        }

        throw DriveStorageException(
          type: statusCode == 401
              ? DriveStorageErrorType.unauthenticated
              : defaultFailureType,
          message: 'Google Drive HTTP API error status: $statusCode',
        );
      } catch (e) {
        try {
          activeRequest?.abort();
        } catch (_) {}
        if (e is DriveStorageException) rethrow;
        if (attempt < maxAttempts) {
          await Future.delayed(Duration(milliseconds: 1000 * attempt));
          continue;
        }
        throw DriveStorageException(
          type: DriveStorageErrorType.networkUnavailable,
          message: e is TimeoutException
              ? 'Google Drive request timed out: ${e.toString()}'
              : 'Network socket failure communicating with Google Drive: ${e.toString()}',
        );
      }
    }

    throw const DriveStorageException(
      type: DriveStorageErrorType.networkUnavailable,
      message:
          'Google Drive REST operation failed after maximum retry attempts',
    );
  }

  static int _getBackoffMs(int attempt, HttpHeaders headers) {
    final retryAfterHeader = headers.value('retry-after');
    if (retryAfterHeader != null) {
      final seconds = int.tryParse(retryAfterHeader);
      if (seconds != null) return seconds * 1000;
    }
    return 1000 * (1 << (attempt - 1)); // 1s, 2s, 4s
  }

  static bool _matchesListedBackupIdentity({
    required String fileUserIdHash,
    required String? fileHashAlgorithm,
    required String standardProviderUserIdHash,
    required String standardFallbackUserIdHash,
    required String legacyProviderUserIdHash,
    required String legacyFallbackUserIdHash,
  }) {
    if (fileUserIdHash.isEmpty ||
        !BackupIntegrity.isValidSha256Hex(fileUserIdHash)) {
      return false;
    }
    if (fileHashAlgorithm == BackupFormat.standardHashAlgorithm) {
      return fileUserIdHash == standardProviderUserIdHash ||
          fileUserIdHash == standardFallbackUserIdHash;
    }
    if (fileHashAlgorithm == null || fileHashAlgorithm.isEmpty) {
      return fileUserIdHash == standardProviderUserIdHash ||
          fileUserIdHash == standardFallbackUserIdHash ||
          fileUserIdHash == legacyProviderUserIdHash ||
          fileUserIdHash == legacyFallbackUserIdHash;
    }
    return false;
  }

  static bool _verifyDownloadedArchiveSha256({
    required List<int> mediaBytes,
    required String expectedSha256,
    required bool hasHashAlgorithmKey,
    required String? expectedHashAlgorithm,
  }) {
    if (!BackupIntegrity.isValidSha256Hex(expectedSha256)) {
      return false;
    }
    if (hasHashAlgorithmKey) {
      if (expectedHashAlgorithm != BackupFormat.standardHashAlgorithm) {
        return false;
      }
      if (BackupIntegrity.sha256Bytes(mediaBytes) != expectedSha256) {
        return false;
      }
      return _hasMatchingManifestHashAlgorithm(mediaBytes);
    }
    if (BackupIntegrity.sha256Bytes(mediaBytes) == expectedSha256) {
      return true;
    }
    if (_isPreP04LegacyArchiveBytes(mediaBytes)) {
      return BackupIntegrity.legacyPreP04Sha256Bytes(mediaBytes) ==
          expectedSha256;
    }
    return false;
  }

  static bool _hasMatchingManifestHashAlgorithm(List<int> mediaBytes) {
    try {
      final entries = ZipDecoder.decode(mediaBytes);
      for (final entry in entries) {
        if (entry.name == BackupFormat.manifestFileName) {
          final manifest =
              BackupManifest.fromJsonString(utf8.decode(entry.data));
          if (!manifest.isStandardSha256) {
            return false;
          }
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  static bool _isPreP04LegacyArchiveBytes(List<int> bytes) {
    try {
      final entries = ZipDecoder.decode(bytes);
      for (final entry in entries) {
        if (entry.name == BackupFormat.manifestFileName) {
          final decoded = jsonDecode(utf8.decode(entry.data));
          return decoded is Map<String, dynamic> &&
              !decoded.containsKey('hashAlgorithm');
        }
      }
    } catch (_) {}
    return false;
  }

  static String _formatTimestamp(DateTime dt) {
    final u = dt.toUtc();
    final y = u.year.toString().padLeft(4, '0');
    final m = u.month.toString().padLeft(2, '0');
    final d = u.day.toString().padLeft(2, '0');
    final hh = u.hour.toString().padLeft(2, '0');
    final mm = u.minute.toString().padLeft(2, '0');
    final ss = u.second.toString().padLeft(2, '0');
    return '${y}${m}${d}_${hh}${mm}${ss}';
  }
}

/// Account-pinned Android authorization client using google_sign_in_android's
/// Pigeon channel directly so background/cold-start Drive authorization ALWAYS
/// binds [PlatformAuthorizationRequest.accountEmail] to the active user's email
/// instead of falling back to GoogleSignIn.instance's unscoped client.
class _AndroidAccountPinnedAuthorizationClient
    implements GoogleSignInAuthorizationClient {
  static const String _authorizeChannelName =
      'dev.flutter.pigeon.google_sign_in_android.GoogleSignInApi.authorize';
  static const String _clearTokenChannelName =
      'dev.flutter.pigeon.google_sign_in_android.GoogleSignInApi.clearAuthorizationToken';

  static const StandardMessageCodec _codec = _GoogleSignInAndroidPigeonCodec();

  final String accountEmail;
  final BinaryMessenger? _binaryMessenger;

  const _AndroidAccountPinnedAuthorizationClient({
    required this.accountEmail,
    BinaryMessenger? binaryMessenger,
  }) : _binaryMessenger = binaryMessenger;

  @override
  Future<GoogleSignInClientAuthorization?> authorizationForScopes(
    List<String> scopes,
  ) {
    return _authorize(scopes, promptIfUnauthorized: false);
  }

  @override
  Future<GoogleSignInClientAuthorization> authorizeScopes(
    List<String> scopes,
  ) async {
    final result = await _authorize(scopes, promptIfUnauthorized: true);
    if (result == null) {
      throw const GoogleSignInException(
        code: GoogleSignInExceptionCode.unknownError,
        description: 'Platform returned null unexpectedly.',
      );
    }
    return result;
  }

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    bool promptIfNecessary = false,
  }) async {
    final authz = await authorizationForScopes(scopes) ??
        (promptIfNecessary ? await authorizeScopes(scopes) : null);
    if (authz == null) return null;
    return <String, String>{
      'Authorization': 'Bearer ${authz.accessToken}',
      'X-Goog-AuthUser': '0',
    };
  }

  @override
  Future<GoogleSignInServerAuthorization?> authorizeServer(
    List<String> scopes,
  ) {
    throw UnimplementedError(
      'authorizeServer is not supported by _AndroidAccountPinnedAuthorizationClient',
    );
  }

  @override
  Future<void> clearAuthorizationToken({required String accessToken}) async {
    final channel = BasicMessageChannel<Object?>(
      _clearTokenChannelName,
      _codec,
      binaryMessenger: _binaryMessenger,
    );
    final reply = await channel.send(<Object?>[accessToken]) as List<Object?>?;
    _extractReply(reply, _clearTokenChannelName, isNullValid: true);
  }

  Future<GoogleSignInClientAuthorization?> _authorize(
    List<String> scopes, {
    required bool promptIfUnauthorized,
  }) async {
    final channel = BasicMessageChannel<Object?>(
      _authorizeChannelName,
      _codec,
      binaryMessenger: _binaryMessenger,
    );
    final reply = await channel.send(<Object?>[
      _AndroidPlatformAuthorizationRequest(
        scopes: scopes,
        accountEmail: accountEmail,
      ),
      promptIfUnauthorized,
    ]) as List<Object?>?;

    final decoded =
        _extractReply(reply, _authorizeChannelName, isNullValid: false);
    if (decoded is _AndroidAuthorizeFailure) {
      // AuthorizeFailureType.unauthorized (index 0) means prompting wasn't
      // permitted and no silent authorization exists.
      if (decoded.typeIndex == 0) {
        return null;
      }
      final code = switch (decoded.typeIndex) {
        2 => GoogleSignInExceptionCode.canceled,
        4 => GoogleSignInExceptionCode.uiUnavailable,
        _ => GoogleSignInExceptionCode.unknownError,
      };
      throw GoogleSignInException(
        code: code,
        description: decoded.message,
        details: decoded.details,
      );
    }
    if (decoded is _AndroidPlatformAuthorizationResult) {
      final token = decoded.accessToken;
      if (token == null || token.isEmpty) {
        return null;
      }
      return GoogleSignInClientAuthorization(accessToken: token);
    }
    throw const GoogleSignInException(
      code: GoogleSignInExceptionCode.unknownError,
      description: 'Unexpected Pigeon response from GoogleSignInApi.authorize',
    );
  }

  static Object? _extractReply(
    List<Object?>? replyList,
    String channelName, {
    required bool isNullValid,
  }) {
    if (replyList == null) {
      throw PlatformException(
        code: 'channel-error',
        message: 'Unable to establish connection on channel: "$channelName".',
      );
    }
    if (replyList.length > 1) {
      throw PlatformException(
        code: replyList[0]! as String,
        message: replyList[1] as String?,
        details: replyList[2],
      );
    }
    if (!isNullValid && replyList.isNotEmpty && replyList[0] == null) {
      throw PlatformException(
        code: 'null-error',
        message: 'Host platform returned null value for non-null return value.',
      );
    }
    return replyList.isEmpty ? null : replyList[0];
  }
}

class _AndroidPlatformAuthorizationRequest {
  final List<String> scopes;
  final String accountEmail;

  const _AndroidPlatformAuthorizationRequest({
    required this.scopes,
    required this.accountEmail,
  });

  List<Object?> encode() => <Object?>[
        scopes,
        null, // hostedDomain
        accountEmail,
        null, // serverClientIdForForcedRefreshToken
      ];
}

class _AndroidAuthorizeFailure {
  final int typeIndex;
  final String? message;
  final String? details;

  const _AndroidAuthorizeFailure({
    required this.typeIndex,
    this.message,
    this.details,
  });
}

class _AndroidPlatformAuthorizationResult {
  final String? accessToken;

  const _AndroidPlatformAuthorizationResult({this.accessToken});
}

/// Wire-compatible subset of google_sign_in_android's Pigeon StandardMessageCodec
/// (tag 130: AuthorizeFailureType, 131: PlatformAuthorizationRequest,
///  138: AuthorizeFailure, 139: PlatformAuthorizationResult).
class _GoogleSignInAndroidPigeonCodec extends StandardMessageCodec {
  const _GoogleSignInAndroidPigeonCodec();

  @override
  void writeValue(WriteBuffer buffer, Object? value) {
    if (value is _AndroidPlatformAuthorizationRequest) {
      buffer.putUint8(131);
      writeValue(buffer, value.encode());
    } else {
      super.writeValue(buffer, value);
    }
  }

  @override
  Object? readValueOfType(int type, ReadBuffer buffer) {
    switch (type) {
      case 130:
        return readValue(buffer) as int?;
      case 138:
        final list = readValue(buffer)! as List<Object?>;
        return _AndroidAuthorizeFailure(
          typeIndex: (list[0] as int?) ?? 1,
          message: list[1] as String?,
          details: list[2] as String?,
        );
      case 139:
        final list = readValue(buffer)! as List<Object?>;
        return _AndroidPlatformAuthorizationResult(
          accessToken: list[0] as String?,
        );
      default:
        return super.readValueOfType(type, buffer);
    }
  }
}
