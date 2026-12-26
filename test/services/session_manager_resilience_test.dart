import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_notes/controllers/splash_controller.dart';
import 'package:quick_notes/models/session_state.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/repositories/user_repository.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeSecureStorage extends FlutterSecureStorage {
  final Map<String, String> store = {};
  Object? readError;
  Object? writeError;
  Object? deleteError;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (readError != null) throw readError!;
    return store[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (writeError != null) throw writeError!;
    if (value == null) {
      store.remove(key);
    } else {
      store[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (deleteError != null) throw deleteError!;
    store.remove(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SessionManager Secure-Storage Resilience', () {
    late _FakeSecureStorage storage;
    late SessionManager session;

    setUp(() {
      storage = _FakeSecureStorage();
      session = SessionManager.withDependencies(secureStorage: storage);
    });

    test('normal offline session restoration', () async {
      SharedPreferences.setMockInitialValues({
        'has_completed_onboarding': true,
        'session_type': 'offline',
        'active_user_id': 'offline_user_1',
      });

      await session.init();

      expect(session.currentSessionState, SessionState.offline);
      expect(session.activeSessionType, SessionType.offline);
      expect(session.activeUserId, 'offline_user_1');
      expect(session.isOffline, isTrue);
      expect(session.needsSessionRecovery, isFalse);
    });

    test('normal Google session restoration', () async {
      SharedPreferences.setMockInitialValues({
        'has_completed_onboarding': true,
        'session_type': 'google',
        'active_user_id': 'google_user_1',
      });
      storage.store['auth_access_token'] = 'access_123';
      storage.store['auth_id_token'] = 'id_456';

      await session.init();

      expect(session.currentSessionState, SessionState.authenticated);
      expect(session.activeSessionType, SessionType.google);
      expect(session.activeUserId, 'google_user_1');
      expect(session.isAuthenticated, isTrue);
      expect(session.needsSessionRecovery, isFalse);
      expect(await session.getAccessToken(), 'access_123');
      expect(await session.getIdToken(), 'id_456');
    });

    test(
        'secure storage unavailable during startup enters recoveryRequired without crashing or losing identity',
        () async {
      SharedPreferences.setMockInitialValues({
        'has_completed_onboarding': true,
        'session_type': 'google',
        'active_user_id': 'google_user_preserved',
      });
      storage.readError = PlatformException(
        code: 'KeyStoreException',
        message: 'Android Keystore key missing after restore',
      );

      await session.init();

      expect(session.currentSessionState, SessionState.recoveryRequired);
      expect(session.needsSessionRecovery, isTrue);
      expect(
          session.recoveryReason, SessionRecoveryReason.secureStorageUnavailable);
      expect(session.isSecureStorageAvailable, isFalse);
      // Existing identity preserved & NOT converted to offline
      expect(session.activeUserId, 'google_user_preserved');
      expect(session.activeSessionType, SessionType.google);
      expect(session.isOffline, isFalse);
      expect(session.isAuthenticated, isFalse);
    });

    test('missing Keystore key on token read returns null and marks recovery without crashing',
        () async {
      SharedPreferences.setMockInitialValues({
        'has_completed_onboarding': true,
        'session_type': 'google',
        'active_user_id': 'google_user_2',
      });
      await session.init();
      expect(session.currentSessionState, SessionState.authenticated);

      // Simulate Keystore invalidation after init
      storage.readError = PlatformException(
        code: 'BadPaddingException',
        message: 'Key invalidated',
      );

      expect(await session.getAccessToken(), isNull);
      expect(await session.getIdToken(), isNull);
      expect(session.needsSessionRecovery, isTrue);
      expect(
          session.recoveryReason, SessionRecoveryReason.secureStorageUnavailable);
      expect(session.currentSessionState, SessionState.recoveryRequired);
      expect(session.activeUserId, 'google_user_2');
      expect(session.isOffline, isFalse);
    });

    test('corrupted session_type does not silently fall back to offline',
        () async {
      SharedPreferences.setMockInitialValues({
        'has_completed_onboarding': true,
        'session_type': 'corrupted_garbage',
        'active_user_id': 'existing_user_99',
      });

      await session.init();

      expect(session.currentSessionState, SessionState.recoveryRequired);
      expect(session.needsSessionRecovery, isTrue);
      expect(
          session.recoveryReason, SessionRecoveryReason.corruptedSessionMetadata);
      expect(session.activeUserId, 'existing_user_99');
      expect(session.isOffline, isFalse);
    });

    test('active_user_id with missing session_type triggers recoveryRequired instead of creating offline session',
        () async {
      SharedPreferences.setMockInitialValues({
        'has_completed_onboarding': true,
        'active_user_id': 'orphan_user_id',
      });

      await session.init();

      expect(session.currentSessionState, SessionState.recoveryRequired);
      expect(session.needsSessionRecovery, isTrue);
      expect(session.activeUserId, 'orphan_user_id');
      expect(session.isOffline, isFalse);
    });

    test('SplashController does not crash when secure storage fails at startup and routes recoveryRequired to login',
        () async {
      final tempDir = Directory.systemTemp.createTempSync('qn_splash_res_');
      addTearDown(() async {
        await DatabaseService.instance.resetForTesting();
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (call) async => tempDir.path);
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({
        'has_completed_onboarding': true,
        'session_type': 'google',
        'active_user_id': 'google_user_startup_fail',
      });
      storage.readError = PlatformException(
        code: 'KeyStoreException',
        message: 'Keystore unavailable on startup',
      );

      final splash = SplashController(
        secureStorage: storage,
        sessionManager: session,
        userRepository: UserRepository(),
        databaseService: DatabaseService.instance,
      );

      final destination = await splash.initializeAndDetermineDestination(
        minDisplayDuration: Duration.zero,
      );

      expect(destination, SplashDestination.login);
      expect(session.activeUserId, 'google_user_startup_fail');
      expect(session.activeSessionType, SessionType.google);
    });
  });
}
