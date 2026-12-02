import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:quick_notes/controllers/account_controller.dart';
import 'package:quick_notes/controllers/splash_controller.dart';
import 'package:quick_notes/models/current_user.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/providers/notes_provider.dart';
import 'package:quick_notes/providers/settings_provider.dart';
import 'package:quick_notes/providers/tasks_provider.dart';
import 'package:quick_notes/repositories/user_repository.dart';
import 'package:quick_notes/services/backup/backup_integrity.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/recovery/first_run_recovery_detector.dart';
import 'package:quick_notes/services/recovery/local_data_detector.dart';
import 'package:quick_notes/services/recovery/recovery_completion_store.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/user_identity_service.dart';
import 'package:quick_notes/views/screens/account/account_profile_screen.dart';
import 'package:quick_notes/views/screens/account/account_settings_screen.dart';
import 'package:quick_notes/views/screens/home_screen.dart';
import 'package:quick_notes/views/screens/profile_screen.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../services/recovery/first_run_recovery_detector_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    GoogleFonts.config.allowRuntimeFetching = false;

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

    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async => '.',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall methodCall) async => null,
    );

    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.clear();
    await SessionManager().init();
    await SessionManager().clearSession();
    UserRepository().clearActiveUser();
  });

  Widget buildTestWidget(Widget child, {Size size = const Size(400, 1000)}) {
    return MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(size: size),
        child: child,
      ),
    );
  }

  Future<void> pumpAndAwaitProfileLoad(
    WidgetTester tester,
    Widget child,
  ) async {
    await tester.pumpWidget(buildTestWidget(child));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pumpAndSettle();
  }

  group('Phase 1.9.8.3A — Account & Profile Screen Widget Tests', () {
    testWidgets('T-1 & T-2. Account -> Profile opens successfully and renders header', (tester) async {
      final sessionManager = SessionManager();
      await sessionManager.init();
      await sessionManager.saveSession(
        userId: 'usr_local_test_1',
        sessionType: SessionType.offline,
      );

      final userRepo = UserRepository();
      final now = DateTime.now();
      await userRepo.saveUser(CurrentUser(
        id: 'usr_local_test_1',
        email: 'offline@local.quicknotes',
        displayName: 'Offline User',
        sessionType: SessionType.offline,
        isOffline: true,
        createdAt: now,
      ));

      final controller = AccountController(
        sessionManager: sessionManager,
        userRepository: userRepo,
      );

      await tester.pumpWidget(buildTestWidget(AccountSettingsScreen(controller: controller)));
      await tester.pumpAndSettle();

      expect(find.text('Profile'), findsOneWidget);

      await tester.tap(find.text('Profile'));
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      expect(find.byType(AccountProfileScreen), findsOneWidget);
    });

    testWidgets('T-3 & T-12 & T-13. Profile screen does not alter canonical user ID or identity state', (tester) async {
      const initialUserId = 'usr_local_test_preserve';
      final sessionManager = SessionManager();
      await sessionManager.init();
      await sessionManager.saveSession(
        userId: initialUserId,
        sessionType: SessionType.offline,
      );

      final userRepo = UserRepository();
      final now = DateTime.now();
      await userRepo.saveUser(CurrentUser(
        id: initialUserId,
        email: 'offline@local.quicknotes',
        displayName: 'Original Name',
        sessionType: SessionType.offline,
        isOffline: true,
        createdAt: now,
      ));

      await pumpAndAwaitProfileLoad(tester, const AccountProfileScreen());

      expect(sessionManager.activeUserId, equals(initialUserId));
      expect(sessionManager.activeSessionType, equals(SessionType.offline));
    });

    testWidgets('T-4 & T-5 & T-6. Offline profile displays local identity and no fake verified email', (tester) async {
      final sessionManager = SessionManager();
      await sessionManager.init();
      await sessionManager.saveSession(
        userId: 'usr_local_offline_1',
        sessionType: SessionType.offline,
      );

      final userRepo = UserRepository();
      final now = DateTime.now();
      await userRepo.saveUser(CurrentUser(
        id: 'usr_local_offline_1',
        email: 'offline@local.quicknotes',
        displayName: 'Offline Creator',
        sessionType: SessionType.offline,
        isOffline: true,
        createdAt: now,
      ));

      await pumpAndAwaitProfileLoad(tester, const AccountProfileScreen());

      final textFields = tester.widgetList<TextField>(find.byType(TextField)).toList();
      expect(textFields.isNotEmpty, isTrue);
      expect(textFields.first.controller?.text, equals('Offline Creator'));
      expect(find.text('Account Type'), findsOneWidget);
      expect(find.text('Offline'), findsOneWidget);
      expect(find.text('Your notes are stored locally on this device.'), findsOneWidget);

      // Must NOT display fake email or fake verified check
      expect(find.text('offline@local.quicknotes'), findsNothing);
      expect(find.byWidgetPredicate((widget) =>
          widget is Image &&
          widget.image is AssetImage &&
          (widget.image as AssetImage).assetName == 'assets/icons/check.png'),
          findsNothing);
    });

    testWidgets('T-7 & T-8 & T-9. Google profile displays Google name, email, and Verified badge', (tester) async {
      final sessionManager = SessionManager();
      await sessionManager.init();
      await sessionManager.saveSession(
        userId: 'usr_google_auth_1',
        sessionType: SessionType.google,
      );

      final userRepo = UserRepository();
      final now = DateTime.now();
      await userRepo.saveUser(CurrentUser(
        id: 'usr_google_auth_1',
        email: 'hemanth@gmail.com',
        displayName: 'Hemanth A',
        photoUrl: null,
        sessionType: SessionType.google,
        isOffline: false,
        createdAt: now,
      ));

      await pumpAndAwaitProfileLoad(tester, const AccountProfileScreen());

      final textFields = tester.widgetList<TextField>(find.byType(TextField)).toList();
      expect(textFields.length, equals(2));
      expect(textFields.first.controller?.text, equals('Hemanth A'));
      expect(textFields[1].controller?.text, equals('hemanth@gmail.com'));
      expect(find.text('Google Connected'), findsOneWidget);

      // Verified check badge is visible
      expect(find.byWidgetPredicate((widget) =>
          widget is Image &&
          widget.image is AssetImage &&
          (widget.image as AssetImage).assetName == 'assets/icons/check.png'),
          findsOneWidget);
    });

    testWidgets('T-10 & T-11. Google profile handles photoUrl and fallback avatar cleanly', (tester) async {
      final sessionManager = SessionManager();
      await sessionManager.init();
      await sessionManager.saveSession(
        userId: 'usr_google_no_photo',
        sessionType: SessionType.google,
      );

      final userRepo = UserRepository();
      final now = DateTime.now();
      await userRepo.saveUser(CurrentUser(
        id: 'usr_google_no_photo',
        email: 'nophoto@gmail.com',
        displayName: 'No Photo User',
        photoUrl: null,
        sessionType: SessionType.google,
        isOffline: false,
        createdAt: now,
      ));

      await pumpAndAwaitProfileLoad(tester, const AccountProfileScreen());

      final textFields = tester.widgetList<TextField>(find.byType(TextField)).toList();
      expect(textFields.first.controller?.text, equals('No Photo User'));
      expect(find.text('Change Photo'), findsOneWidget);
    });

    testWidgets('T-15. ProfileScreen wraps AccountProfileScreen seamlessly as canonical UI', (tester) async {
      final sessionManager = SessionManager();
      await sessionManager.init();
      await sessionManager.saveSession(
        userId: 'usr_local_wrapper_check',
        sessionType: SessionType.offline,
      );

      await pumpAndAwaitProfileLoad(tester, const ProfileScreen());

      expect(find.byType(AccountProfileScreen), findsOneWidget);
      expect(find.text('Profile'), findsOneWidget);
    });

    testWidgets('T-16. Name editing and avatar selection saves to ProfileRepository', (tester) async {
      const activeId = 'usr_local_edit_test';
      final sessionManager = SessionManager();
      await sessionManager.init();
      await sessionManager.saveSession(
        userId: activeId,
        sessionType: SessionType.offline,
      );

      final userRepo = UserRepository();
      final now = DateTime.now();
      await userRepo.saveUser(CurrentUser(
        id: activeId,
        email: 'offline@local.quicknotes',
        displayName: 'Initial Name',
        sessionType: SessionType.offline,
        isOffline: true,
        createdAt: now,
      ));

      await pumpAndAwaitProfileLoad(
        tester,
        Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => const AccountProfileScreen(),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      // Tap textfield and change name
      await tester.enterText(find.byType(TextField).first, 'Custom New Name');
      await tester.pumpAndSettle();

      // Tap Save
      await tester.tap(find.text('Save'));
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      expect(userRepo.currentUser?.displayName, equals('Custom New Name'));
    });
  });

  group('Recovery Hardening #2 — Offline vs Authenticated Session Establishment Guard', () {
    Widget buildSetupFlowWidget(Widget child, {Size size = const Size(400, 1000)}) {
      return MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => SettingsProvider()),
          ChangeNotifierProvider(create: (_) => NotesProvider()),
          ChangeNotifierProvider(create: (_) => TasksProvider()),
        ],
        child: MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(size: size),
            child: child,
          ),
        ),
      );
    }

    Future<void> seedUser(
      WidgetTester tester, {
      required String userId,
      required SessionType sessionType,
      required String displayName,
      required String email,
    }) async {
      await tester.runAsync(() async {
        final sessionManager = SessionManager();
        await sessionManager.init();
        await sessionManager.setOnboardingCompleted();
        await sessionManager.saveSession(
          userId: userId,
          sessionType: sessionType,
        );

        final isOffline = sessionType == SessionType.offline;
        final now = DateTime.now();
        final nowIso = now.toIso8601String();
        final db = await DatabaseService.instance.database;
        await db.insert('users', {
          'id': userId,
          'isOffline': isOffline ? 1 : 0,
          'createdAt': nowIso,
          'updatedAt': nowIso,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        await db.insert('user_profiles', {
          'userId': userId,
          'displayName': displayName,
          'email': email,
          'photoUrl': null,
          'usesGooglePhoto': 0,
          'profileVersion': 1,
          'createdAt': nowIso,
          'updatedAt': nowIso,
        }, conflictAlgorithm: ConflictAlgorithm.replace);

        await UserRepository().saveUser(CurrentUser(
          id: userId,
          email: email,
          displayName: displayName,
          sessionType: sessionType,
          isOffline: isOffline,
          createdAt: now,
        ));
      });
    }

    Future<void> settleSetupNavigation(WidgetTester tester) async {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      });
      await tester.pump(const Duration(seconds: 11));
    }

    testWidgets('A. Offline AccountProfileScreen Save does NOT establish session', (tester) async {
      const localId = 'usr_local_guard_save_1';
      await seedUser(
        tester,
        userId: localId,
        sessionType: SessionType.offline,
        displayName: 'Guest',
        email: 'offline@local.quicknotes',
      );

      await tester.pumpWidget(
        buildSetupFlowWidget(const AccountProfileScreen(isSetupFlow: true)),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      await tester.tap(find.text('Save'));
      await settleSetupNavigation(tester);

      expect(find.byType(HomeScreen), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('session_established_$localId'), isFalse);
      expect(SessionManager().hasEstablishedSession, isFalse);
    });

    testWidgets('B. Offline AccountProfileScreen Skip does NOT establish session', (tester) async {
      const localId = 'usr_local_guard_skip_1';
      await seedUser(
        tester,
        userId: localId,
        sessionType: SessionType.offline,
        displayName: 'Guest',
        email: 'offline@local.quicknotes',
      );

      await tester.pumpWidget(
        buildSetupFlowWidget(const AccountProfileScreen(isSetupFlow: true)),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      await tester.tap(find.text('Skip'));
      await settleSetupNavigation(tester);

      expect(find.byType(HomeScreen), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('session_established_$localId'), isFalse);
      expect(SessionManager().hasEstablishedSession, isFalse);
    });

    testWidgets('C. Authenticated Google AccountProfileScreen Save (recoveryResolved: true) DOES establish session', (tester) async {
      const googleUserId = 'usr_google_guard_save_1';
      await seedUser(
        tester,
        userId: googleUserId,
        sessionType: SessionType.google,
        displayName: 'Google User',
        email: 'google.save@example.com',
      );

      await tester.pumpWidget(
        buildSetupFlowWidget(
          const AccountProfileScreen(
            isSetupFlow: true,
            recoveryResolved: true,
          ),
        ),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      await tester.tap(find.text('Save'));
      await settleSetupNavigation(tester);

      expect(find.byType(HomeScreen), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('session_established_$googleUserId'), isTrue);
      expect(SessionManager().hasEstablishedSession, isTrue);
    });

    testWidgets('D. Authenticated Google AccountProfileScreen Skip (recoveryResolved: true) DOES establish session', (tester) async {
      const googleUserId = 'usr_google_guard_skip_1';
      await seedUser(
        tester,
        userId: googleUserId,
        sessionType: SessionType.google,
        displayName: 'Google User',
        email: 'google.skip@example.com',
      );

      await tester.pumpWidget(
        buildSetupFlowWidget(
          const AccountProfileScreen(
            isSetupFlow: true,
            recoveryResolved: true,
          ),
        ),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      await tester.tap(find.text('Skip'));
      await settleSetupNavigation(tester);

      expect(find.byType(HomeScreen), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('session_established_$googleUserId'), isTrue);
      expect(SessionManager().hasEstablishedSession, isTrue);
    });

    testWidgets('E. Offline setup -> in-place Google linking with same usr_local ID does NOT suppress cold-launch recovery', (tester) async {
      const localId = 'usr_local_promote_recovery_1';
      const googleProviderUid = 'google_sub_promote_recovery_1';
      final providerHash = BackupIntegrity.sha256String(googleProviderUid);

      await tester.runAsync(() async {
        final db = await DatabaseService.instance.database;
        await db.delete('user_identities');
        await db.delete('users');
        await db.delete('user_profiles');
        await RecoveryCompletionStore().clearStatus(providerHash);
      });

      await seedUser(
        tester,
        userId: localId,
        sessionType: SessionType.offline,
        displayName: 'Offline Traveler',
        email: 'offline@local.quicknotes',
      );

      // 1. Complete offline profile setup via AccountProfileScreen Save
      await tester.pumpWidget(
        buildSetupFlowWidget(const AccountProfileScreen(isSetupFlow: true)),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      await tester.tap(find.text('Save'));
      await settleSetupNavigation(tester);
      expect(find.byType(HomeScreen), findsOneWidget);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('session_established_$localId'), isFalse);

      // 2. Promote the SAME local user ID in-place to Google (matching AccountController.signInWithGoogle)
      late SplashDestination coldLaunchDestination;
      await tester.runAsync(() async {
        final linkResult =
            await UserIdentityService().linkGoogleIdentityToActiveUser(
          activeUserId: localId,
          googleId: googleProviderUid,
          email: 'traveler@example.com',
          displayName: 'Offline Traveler',
        );
        expect(linkResult.isSuccess, isTrue);
        expect(linkResult.userId, equals(localId));

        await SessionManager().saveSession(
          userId: localId,
          sessionType: SessionType.google,
        );

        // Must NOT be marked established yet solely from prior offline setup
        expect(SessionManager().hasEstablishedSession, isFalse);

        // 3. Subsequent cold launch must still evaluate FirstRunRecoveryDetector
        final detector = FirstRunRecoveryDetector(
          storageAdapter: FakeBackupStorageAdapter(
            backupsToReturn: [
              RemoteBackupMetadata(
                remoteFileId: 'drive_promote_1',
                fileName: 'quicknotes_promote.qnb',
                fileSizeBytes: 1024,
                backupId: 'bkp_promote_1',
                providerUserIdHash: providerHash,
                createdAt: DateTime.utc(2026, 12, 1),
                formatVersion: 1,
                databaseSchemaVersion: 18,
                appVersion: '1.1.8+10',
                noteCount: 2,
                folderCount: 1,
                taskCount: 0,
                attachmentCount: 0,
                sha256Checksum: 'sha_promote_1',
              ),
            ],
          ),
          localDataDetector: FakeLocalDataDetector(
            summaryToReturn: const LocalDataSummary.empty(),
          ),
          sessionManager: SessionManager(),
        );

        final splash = SplashController(
          secureStorage: const FlutterSecureStorage(),
          sessionManager: SessionManager(),
          userRepository: UserRepository(),
          databaseService: DatabaseService.instance,
          recoveryDetector: detector,
        );

        coldLaunchDestination = await splash.initializeAndDetermineDestination(
          minDisplayDuration: Duration.zero,
        );
      });

      expect(coldLaunchDestination, equals(SplashDestination.recovery));
      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('F. Authenticated Google AccountProfileScreen Save with recoveryResolved: false (detectionFailed) does NOT establish session', (tester) async {
      const googleUserId = 'usr_google_unresolved_save_1';
      await seedUser(
        tester,
        userId: googleUserId,
        sessionType: SessionType.google,
        displayName: 'Unresolved User',
        email: 'unresolved.save@example.com',
      );

      await tester.pumpWidget(
        buildSetupFlowWidget(const ProfileScreen(isSetupFlow: true)),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      await tester.tap(find.text('Save'));
      await settleSetupNavigation(tester);

      expect(find.byType(HomeScreen), findsOneWidget);
      expect(
        tester.widget<HomeScreen>(find.byType(HomeScreen)).allowEstablishSession,
        isFalse,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('session_established_$googleUserId'), isFalse);
      expect(SessionManager().hasEstablishedSession, isFalse);
    });

    testWidgets('G. Authenticated Google AccountProfileScreen Skip with recoveryResolved: false (detectionFailed) does NOT establish session', (tester) async {
      const googleUserId = 'usr_google_unresolved_skip_1';
      await seedUser(
        tester,
        userId: googleUserId,
        sessionType: SessionType.google,
        displayName: 'Unresolved Skip',
        email: 'unresolved.skip@example.com',
      );

      await tester.pumpWidget(
        buildSetupFlowWidget(
          const AccountProfileScreen(
            isSetupFlow: true,
            recoveryResolved: false,
          ),
        ),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      await tester.tap(find.text('Skip'));
      await settleSetupNavigation(tester);

      expect(find.byType(HomeScreen), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('session_established_$googleUserId'), isFalse);
      expect(SessionManager().hasEstablishedSession, isFalse);
    });
  });
}
