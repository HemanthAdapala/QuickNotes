import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/controllers/first_run_recovery_controller.dart';
import 'package:quick_notes/controllers/splash_controller.dart';
import 'package:quick_notes/models/current_user.dart';
import 'package:quick_notes/models/session_state.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/providers/notes_provider.dart';
import 'package:quick_notes/providers/settings_provider.dart';
import 'package:quick_notes/providers/tasks_provider.dart';
import 'package:quick_notes/repositories/user_repository.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/recovery/first_run_recovery_detector.dart';
import 'package:quick_notes/services/recovery/first_run_recovery_state.dart';
import 'package:quick_notes/services/recovery/local_data_detector.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/views/screens/first_run_recovery_screen.dart';
import 'package:quick_notes/views/screens/home_screen.dart';
import 'package:quick_notes/views/screens/login_screen.dart';
import 'package:quick_notes/views/screens/passcode_lock_screen.dart';
import 'package:quick_notes/views/screens/profile_screen.dart';
import 'package:quick_notes/views/screens/splash_screen.dart';
import 'package:quick_notes/views/screens/welcome_screen.dart';

/// Fake FlutterSecureStorage for non-hanging async reads
class FakeFlutterSecureStorage extends Fake implements FlutterSecureStorage {
  final Map<String, String> _storage;
  FakeFlutterSecureStorage([Map<String, String>? initialData])
      : _storage = initialData ?? <String, String>{};

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _storage[key];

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
    if (value != null) {
      _storage[key] = value;
    } else {
      _storage.remove(key);
    }
  }

  @override
  Future<void> deleteAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    _storage.clear();
  }
}

/// Fake DatabaseService for fast test execution
class FakeDatabaseService extends Fake implements DatabaseService {
  Database? _db;

  @override
  Future<Database> get database async {
    _db ??= await openDatabase(inMemoryDatabasePath);
    return _db!;
  }
}

/// Fake SessionManager for Splash Navigation Tests
class FakeSessionManager implements SessionManager {
  SessionState sessionStateToReturn = SessionState.authenticated;
  SessionType activeSessionTypeToReturn = SessionType.google;
  String? activeUserIdToReturn = 'usr_test_123';
  bool hasEstablishedSessionToReturn = false;

  @override
  bool get hasEstablishedSession => hasEstablishedSessionToReturn;

  @override
  Future<void> markSessionEstablished({String? userId}) async {
    hasEstablishedSessionToReturn = true;
  }

  @override
  void resetForTesting() {
    hasEstablishedSessionToReturn = false;
  }

  @override
  bool get isInitialized => true;

  @override
  SessionState get currentSessionState => sessionStateToReturn;

  @override
  SessionType get activeSessionType => activeSessionTypeToReturn;

  @override
  String? get activeUserId => activeUserIdToReturn;

  @override
  String get userId => activeUserIdToReturn ?? '';

  @override
  String get provider => activeSessionTypeToReturn.toValue();

  @override
  bool get hasCompletedOnboarding => sessionStateToReturn != SessionState.firstLaunch;

  @override
  bool get isLoggedIn => sessionStateToReturn != SessionState.noSession;

  @override
  Future<void> setOnboardingCompleted() async {}

  @override
  Future<void> init() async {}

  @override
  Future<void> saveSession({
    required String userId,
    required SessionType sessionType,
    String? accessToken,
    String? idToken,
  }) async {
    activeUserIdToReturn = userId;
    activeSessionTypeToReturn = sessionType;
    sessionStateToReturn = SessionState.authenticated;
  }

  @override
  Future<void> clearSession() async {
    sessionStateToReturn = SessionState.noSession;
    activeUserIdToReturn = null;
    activeSessionTypeToReturn = SessionType.offline;
  }

  @override
  Future<String?> getAccessToken() async => 'ya29.test';

  @override
  Future<String?> getIdToken() async => 'id.token';

  @override
  bool get isAuthenticated => sessionStateToReturn == SessionState.authenticated;

  @override
  bool get isOffline => sessionStateToReturn == SessionState.offline;
}

/// Fake UserRepository for Splash Tests
class FakeSplashUserRepository implements UserRepository {
  CurrentUser? userToReturn;
  bool profileCompleted = true;

  @override
  CurrentUser? get currentUser => userToReturn;

  @override
  Future<void> saveUser(CurrentUser user) async {
    userToReturn = user;
  }

  @override
  Future<CurrentUser?> getUserById(String id) async => userToReturn;

  @override
  Future<CurrentUser?> restoreActiveSession() async => userToReturn;

  @override
  Future<bool> hasCompletedProfile() async => profileCompleted;

  @override
  Future<void> clearActiveUser() async {
    userToReturn = null;
  }
}

/// Fake Recovery Detector for Splash Tests
class FakeSplashRecoveryDetector implements FirstRunRecoveryDetector {
  FirstRunRecoveryResult resultToReturn;
  int checkEligibilityCalls = 0;

  FakeSplashRecoveryDetector({
    required this.resultToReturn,
  });

  @override
  Future<FirstRunRecoveryResult> checkEligibility({
    String? overrideUserId,
    String? overrideProviderUserIdHash,
    SessionType? overrideSessionType,
  }) async {
    checkEligibilityCalls++;
    return resultToReturn;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempTestDir;
  final secureStorageData = <String, String>{};

  final sampleBackup = RemoteBackupMetadata(
    remoteFileId: 'splash_drive_backup_1',
    fileName: 'quicknotes_splash.qnb',
    fileSizeBytes: 10240,
    backupId: 'backup_splash_uuid',
    providerUserIdHash: 'splash_hash_123',
    createdAt: DateTime.utc(2026, 8, 18, 11, 0),
    formatVersion: 1,
    databaseSchemaVersion: 18,
    appVersion: '1.0.0',
    noteCount: 8,
    folderCount: 1,
    taskCount: 2,
    attachmentCount: 0,
    sha256Checksum: 'splash_chk',
  );

  final eligibleResult = FirstRunRecoveryResult(
    state: FirstRunRecoveryState.eligibleEmptyLocal,
    localSummary: const LocalDataSummary.empty(),
    recommendedBackup: sampleBackup,
    eligibleBackups: [sampleBackup],
  );

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final warmupDb = await openDatabase(inMemoryDatabasePath);
    await warmupDb.close();

    GoogleFonts.config.allowRuntimeFetching = false;
    tempTestDir = await Directory.systemTemp.createTemp('splash_nav_tests_');
    SharedPreferences.setMockInitialValues({});

    late final MessageHandler fontHandler;
    fontHandler = (ByteData? message) async {
      if (message == null) return null;
      final Uint8List list = message.buffer.asUint8List(message.offsetInBytes, message.lengthInBytes);
      final String key = utf8.decode(list);
      if (key.startsWith('google_fonts/')) {
        return ByteData(16);
      }
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler('flutter/assets', null);
      try {
        return await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .send('flutter/assets', message);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMessageHandler('flutter/assets', fontHandler);
      }
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler('flutter/assets', fontHandler);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async => tempTestDir.path,
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall methodCall) async {
        if (methodCall.method == 'read') {
          final key = methodCall.arguments['key'] as String;
          return secureStorageData[key];
        } else if (methodCall.method == 'write') {
          final key = methodCall.arguments['key'] as String;
          final value = methodCall.arguments['value'] as String?;
          if (value != null) {
            secureStorageData[key] = value;
          } else {
            secureStorageData.remove(key);
          }
          return null;
        } else if (methodCall.method == 'deleteAll') {
          secureStorageData.clear();
          return null;
        }
        return null;
      },
    );
  });

  tearDownAll(() async {
    try {
      if (tempTestDir.existsSync()) {
        await tempTestDir.delete(recursive: true);
      }
    } catch (_) {}
  });

  setUp(() async {
    secureStorageData.clear();
    SharedPreferences.setMockInitialValues({
      'has_completed_onboarding': true,
      'app_lock_enabled': false,
    });
    await SessionManager().init();
  });

  Widget createSplashTestWidget({required SplashController controller}) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => NotesProvider()),
        ChangeNotifierProvider(create: (_) => TasksProvider()),
        ChangeNotifierProvider(create: (_) => SettingsProvider()),
      ],
      child: MaterialApp(
        home: SplashScreen(splashController: controller),
      ),
    );
  }

  group('SplashScreen Recovery Navigation Integration Tests', () {
    testWidgets('00. Pre-warm test environment', (tester) async {
      final fakeDetector = FakeSplashRecoveryDetector(
        resultToReturn: const FirstRunRecoveryResult.noRecoveryRequired(),
      );
      final fakeSessionManager = FakeSessionManager();
      fakeSessionManager.sessionStateToReturn = SessionState.firstLaunch;
      final controller = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: fakeSessionManager,
        databaseService: FakeDatabaseService(),
        recoveryDetector: fakeDetector,
      );
      await tester.pumpWidget(createSplashTestWidget(controller: controller));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('45. Cold launch with recovery eligible navigates to FirstRunRecoveryScreen', (tester) async {
      final fakeDetector = FakeSplashRecoveryDetector(resultToReturn: eligibleResult);
      final fakeSessionManager = FakeSessionManager();
      fakeSessionManager.sessionStateToReturn = SessionState.authenticated;
      fakeSessionManager.activeSessionTypeToReturn = SessionType.google;
      final fakeRepo = FakeSplashUserRepository();
      fakeRepo.userToReturn = CurrentUser(
        id: 'usr_cold_google_1',
        email: 'cold@example.com',
        displayName: 'Cold User',
        sessionType: SessionType.google,
        isOffline: false,
        createdAt: DateTime.utc(2026, 1, 1),
      );

      final controller = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: fakeSessionManager,
        userRepository: fakeRepo,
        databaseService: FakeDatabaseService(),
        recoveryDetector: fakeDetector,
      );

      await tester.pumpWidget(createSplashTestWidget(controller: controller));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(FirstRunRecoveryScreen), findsOneWidget);
      expect(find.byType(SplashScreen), findsNothing);
      expect(fakeDetector.checkEligibilityCalls, equals(1));
    });

    testWidgets('46. Cold launch without recovery eligibility navigates to HomeScreen', (tester) async {
      final fakeDetector = FakeSplashRecoveryDetector(
        resultToReturn: const FirstRunRecoveryResult.noRecoveryRequired(),
      );
      final fakeSessionManager = FakeSessionManager();
      fakeSessionManager.sessionStateToReturn = SessionState.authenticated;
      fakeSessionManager.activeSessionTypeToReturn = SessionType.google;
      final fakeRepo = FakeSplashUserRepository();
      fakeRepo.userToReturn = CurrentUser(
        id: 'usr_cold_google_2',
        email: 'cold2@example.com',
        displayName: 'Cold User 2',
        sessionType: SessionType.google,
        isOffline: false,
        createdAt: DateTime.utc(2026, 1, 1),
      );

      final controller = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: fakeSessionManager,
        userRepository: fakeRepo,
        databaseService: FakeDatabaseService(),
        recoveryDetector: fakeDetector,
      );

      await tester.pumpWidget(createSplashTestWidget(controller: controller));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(HomeScreen), findsOneWidget);
      expect(find.byType(SplashScreen), findsNothing);
      expect(find.byType(FirstRunRecoveryScreen), findsNothing);

      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('47. Offline session cold launch bypasses detector and navigates to HomeScreen', (tester) async {
      final fakeDetector = FakeSplashRecoveryDetector(resultToReturn: eligibleResult);
      final fakeSessionManager = FakeSessionManager();
      fakeSessionManager.sessionStateToReturn = SessionState.offline;
      fakeSessionManager.activeSessionTypeToReturn = SessionType.offline;
      final fakeRepo = FakeSplashUserRepository();
      fakeRepo.userToReturn = CurrentUser(
        id: 'usr_cold_offline',
        email: 'offline@device.local',
        displayName: 'Offline User',
        sessionType: SessionType.offline,
        isOffline: true,
        createdAt: DateTime.utc(2026, 1, 1),
      );

      final controller = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: fakeSessionManager,
        userRepository: fakeRepo,
        databaseService: FakeDatabaseService(),
        recoveryDetector: fakeDetector,
      );

      await tester.pumpWidget(createSplashTestWidget(controller: controller));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(HomeScreen), findsOneWidget);
      expect(find.byType(FirstRunRecoveryScreen), findsNothing);
      expect(fakeDetector.checkEligibilityCalls, equals(0));

      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('48. First launch without onboarding navigates to WelcomeScreen', (tester) async {
      final fakeDetector = FakeSplashRecoveryDetector(resultToReturn: eligibleResult);
      final fakeSessionManager = FakeSessionManager();
      fakeSessionManager.sessionStateToReturn = SessionState.firstLaunch;
      final controller = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: fakeSessionManager,
        databaseService: FakeDatabaseService(),
        recoveryDetector: fakeDetector,
      );

      await tester.pumpWidget(createSplashTestWidget(controller: controller));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(WelcomeScreen), findsOneWidget);
      expect(fakeDetector.checkEligibilityCalls, equals(0));
    });

    testWidgets('49. Logged out session navigates to LoginScreen', (tester) async {
      final fakeDetector = FakeSplashRecoveryDetector(resultToReturn: eligibleResult);
      final fakeSessionManager = FakeSessionManager();
      fakeSessionManager.sessionStateToReturn = SessionState.noSession;
      final fakeRepo = FakeSplashUserRepository();
      fakeRepo.userToReturn = null;

      final controller = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: fakeSessionManager,
        userRepository: fakeRepo,
        databaseService: FakeDatabaseService(),
        recoveryDetector: fakeDetector,
      );

      await tester.pumpWidget(createSplashTestWidget(controller: controller));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(LoginScreen), findsOneWidget);
      expect(find.byType(FirstRunRecoveryScreen), findsNothing);
      expect(fakeDetector.checkEligibilityCalls, equals(0));
    });

    testWidgets('50. Passcode lock routes to PasscodeLockScreen', (tester) async {
      tester.view.physicalSize = const Size(1080, 1920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      secureStorageData['app_lock_enabled'] = 'true';

      final fakeDetector = FakeSplashRecoveryDetector(resultToReturn: eligibleResult);
      final fakeSessionManager = FakeSessionManager();
      fakeSessionManager.sessionStateToReturn = SessionState.authenticated;
      fakeSessionManager.activeSessionTypeToReturn = SessionType.google;
      final fakeRepo = FakeSplashUserRepository();
      fakeRepo.userToReturn = CurrentUser(
        id: 'usr_cold_google_locked',
        email: 'locked@example.com',
        displayName: 'Locked User',
        sessionType: SessionType.google,
        isOffline: false,
        createdAt: DateTime.utc(2026, 1, 1),
      );

      final controller = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: fakeSessionManager,
        userRepository: fakeRepo,
        databaseService: FakeDatabaseService(),
        recoveryDetector: fakeDetector,
      );

      await tester.pumpWidget(createSplashTestWidget(controller: controller));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(PasscodeLockScreen), findsOneWidget);
      expect(find.byType(SplashScreen), findsNothing);
    });

    testWidgets('51-52. Detection failure routes safely to HomeScreen (fail-safe)', (tester) async {
      final fakeDetector = FakeSplashRecoveryDetector(
        resultToReturn: const FirstRunRecoveryResult.detectionFailed(
          failureReason: 'SocketException: Network down',
        ),
      );
      final fakeSessionManager = FakeSessionManager();
      fakeSessionManager.sessionStateToReturn = SessionState.authenticated;
      fakeSessionManager.activeSessionTypeToReturn = SessionType.google;
      final fakeRepo = FakeSplashUserRepository();
      fakeRepo.userToReturn = CurrentUser(
        id: 'usr_cold_google_failsafe',
        email: 'failsafe@example.com',
        displayName: 'Failsafe User',
        sessionType: SessionType.google,
        isOffline: false,
        createdAt: DateTime.utc(2026, 1, 1),
      );

      final controller = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: fakeSessionManager,
        userRepository: fakeRepo,
        databaseService: FakeDatabaseService(),
        recoveryDetector: fakeDetector,
      );

      await tester.pumpWidget(createSplashTestWidget(controller: controller));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(HomeScreen), findsOneWidget);
      expect(find.byType(FirstRunRecoveryScreen), findsNothing);

      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('69-70. Cold launch navigation stack safety: SplashScreen replaced', (tester) async {
      final fakeDetector = FakeSplashRecoveryDetector(resultToReturn: eligibleResult);
      final fakeSessionManager = FakeSessionManager();
      fakeSessionManager.sessionStateToReturn = SessionState.authenticated;
      fakeSessionManager.activeSessionTypeToReturn = SessionType.google;
      final fakeRepo = FakeSplashUserRepository();
      fakeRepo.userToReturn = CurrentUser(
        id: 'usr_cold_google_stack',
        email: 'stack@example.com',
        displayName: 'Stack User',
        sessionType: SessionType.google,
        isOffline: false,
        createdAt: DateTime.utc(2026, 1, 1),
      );

      final controller = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: fakeSessionManager,
        userRepository: fakeRepo,
        databaseService: FakeDatabaseService(),
        recoveryDetector: fakeDetector,
      );

      await tester.pumpWidget(createSplashTestWidget(controller: controller));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(FirstRunRecoveryScreen), findsOneWidget);
      expect(find.byType(SplashScreen), findsNothing);
    });

    testWidgets('71. Splash recovery flow completion navigates to HomeScreen instead of ProfileScreen setup', (tester) async {
      final recoveryController = FirstRunRecoveryController(
        recoveryResult: eligibleResult,
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => NotesProvider()),
            ChangeNotifierProvider(create: (_) => TasksProvider()),
            ChangeNotifierProvider(create: (_) => SettingsProvider()),
          ],
          child: MaterialApp(
            home: FirstRunRecoveryFlow(
              recoveryResult: eligibleResult,
              controller: recoveryController,
              navigateToProfileOnComplete: false,
            ),
          ),
        ),
      );
      await tester.pump();

      await recoveryController.keepLocalData();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(HomeScreen), findsOneWidget);
      expect(find.byType(ProfileScreen), findsNothing);
    });
  });

  group('Hardening #3 Option C — Splash to HomeSession Establishment Guard', () {
    testWidgets('detectionFailed routes to HomeScreen(allowEstablishSession: false) and preserves recovery on next cold launch', (tester) async {
      const userId = 'usr_hardening3_detect_fail_1';
      await SessionManager().clearSession();
      await SessionManager().setOnboardingCompleted();
      await SessionManager().saveSession(
        userId: userId,
        sessionType: SessionType.google,
      );

      final fakeDb = FakeDatabaseService();
      await tester.runAsync(() async {
        await fakeDb.database;
      });

      final fakeRepo = FakeSplashUserRepository();
      fakeRepo.userToReturn = CurrentUser(
        id: userId,
        email: 'failsafe2@example.com',
        displayName: 'Failsafe Launch User',
        sessionType: SessionType.google,
        isOffline: false,
        createdAt: DateTime.utc(2026, 1, 1),
      );

      // Launch 1: detectionFailed -> fail-safe to HomeScreen without establishing session
      final failDetector = FakeSplashRecoveryDetector(
        resultToReturn: const FirstRunRecoveryResult.detectionFailed(
          failureReason: 'Drive permission denied',
        ),
      );
      final controller1 = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: SessionManager(),
        userRepository: fakeRepo,
        databaseService: fakeDb,
        recoveryDetector: failDetector,
      );

      await tester.pumpWidget(createSplashTestWidget(controller: controller1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(HomeScreen), findsOneWidget);
      expect(
        tester.widget<HomeScreen>(find.byType(HomeScreen)).allowEstablishSession,
        isFalse,
      );
      // Let HomeScreen._loadUserData() run to completion
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();

      expect(SessionManager().hasEstablishedSession, isFalse);

      // Launch 2: Drive is now authorized and finds eligible backup -> MUST re-evaluate & enter recovery
      final eligibleDetector = FakeSplashRecoveryDetector(
        resultToReturn: eligibleResult,
      );
      final controller2 = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: SessionManager(),
        userRepository: fakeRepo,
        databaseService: fakeDb,
        recoveryDetector: eligibleDetector,
      );

      final dest2 = await controller2.initializeAndDetermineDestination(
        minDisplayDuration: Duration.zero,
      );
      expect(eligibleDetector.checkEligibilityCalls, equals(1));
      expect(dest2, equals(SplashDestination.recovery));

      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('noRecoveryRequired routes to HomeScreen(allowEstablishSession: true) and skips detector on next cold launch', (tester) async {
      const userId = 'usr_hardening3_no_rec_1';
      await SessionManager().clearSession();
      await SessionManager().setOnboardingCompleted();
      await SessionManager().saveSession(
        userId: userId,
        sessionType: SessionType.google,
      );

      final fakeDb = FakeDatabaseService();
      await tester.runAsync(() async {
        await fakeDb.database;
      });

      final fakeRepo = FakeSplashUserRepository();
      fakeRepo.userToReturn = CurrentUser(
        id: userId,
        email: 'nobackup@example.com',
        displayName: 'No Backup User',
        sessionType: SessionType.google,
        isOffline: false,
        createdAt: DateTime.utc(2026, 1, 1),
      );

      final noRecoveryDetector = FakeSplashRecoveryDetector(
        resultToReturn: const FirstRunRecoveryResult.noRecoveryRequired(),
      );
      final controller1 = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: SessionManager(),
        userRepository: fakeRepo,
        databaseService: fakeDb,
        recoveryDetector: noRecoveryDetector,
      );

      await tester.pumpWidget(createSplashTestWidget(controller: controller1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(HomeScreen), findsOneWidget);
      expect(
        tester.widget<HomeScreen>(find.byType(HomeScreen)).allowEstablishSession,
        isTrue,
      );
      // Let HomeScreen._loadUserData() run to completion and call markSessionEstablished()
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();

      expect(SessionManager().hasEstablishedSession, isTrue);

      // Next cold launch short-circuits directly to Home without calling detector again
      final secondDetector = FakeSplashRecoveryDetector(
        resultToReturn: eligibleResult,
      );
      final controller2 = SplashController(
        secureStorage: FakeFlutterSecureStorage(secureStorageData),
        sessionManager: SessionManager(),
        userRepository: fakeRepo,
        databaseService: fakeDb,
        recoveryDetector: secondDetector,
      );
      final dest2 = await controller2.initializeAndDetermineDestination(
        minDisplayDuration: Duration.zero,
      );
      expect(dest2, equals(SplashDestination.home));
      expect(secondDetector.checkEligibilityCalls, equals(0));

      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('HomeScreen default allowEstablishSession=false does not mark session established', (tester) async {
      const userId = 'usr_hardening3_default_home_1';
      await SessionManager().clearSession();
      await SessionManager().setOnboardingCompleted();
      await SessionManager().saveSession(
        userId: userId,
        sessionType: SessionType.google,
      );
      expect(SessionManager().hasEstablishedSession, isFalse);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => NotesProvider()),
            ChangeNotifierProvider(create: (_) => TasksProvider()),
            ChangeNotifierProvider(create: (_) => SettingsProvider()),
          ],
          child: const MaterialApp(
            home: HomeScreen(),
          ),
        ),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();

      expect(SessionManager().hasEstablishedSession, isFalse);

      await tester.pump(const Duration(seconds: 11));
    });
  });
}
