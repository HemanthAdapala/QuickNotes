import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';
import 'package:workmanager/workmanager.dart';

import 'package:quick_notes/controllers/account_controller.dart';
import 'package:quick_notes/controllers/splash_controller.dart';
import 'package:quick_notes/models/auto_backup_config.dart';
import 'package:quick_notes/models/auto_backup_frequency.dart';
import 'package:quick_notes/models/current_user.dart';
import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/identity_link_result.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/reminder_mode.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/providers/notes_provider.dart';
import 'package:quick_notes/providers/settings_provider.dart';
import 'package:quick_notes/providers/tasks_provider.dart';
import 'package:quick_notes/repositories/auto_backup_settings_repository.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/repositories/user_identity_repository.dart';
import 'package:quick_notes/repositories/user_repository.dart';
import 'package:quick_notes/services/authentication_service.dart';
import 'package:quick_notes/services/backup/auto_backup_coordinator.dart';
import 'package:quick_notes/services/backup/auto_backup_scheduler.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/database_exceptions.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/local_profile_service.dart';
import 'package:quick_notes/services/recent_searches_service.dart';
import 'package:quick_notes/services/recovery/first_run_recovery_detector.dart';
import 'package:quick_notes/services/recovery/first_run_recovery_state.dart';
import 'package:quick_notes/services/recovery/local_data_detector.dart';
import 'package:quick_notes/services/reminder_scheduler.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/task_engine.dart';
import 'package:quick_notes/services/user_identity_service.dart';
import 'package:quick_notes/services/widget_data_adapter.dart';
import 'package:quick_notes/views/screens/account/account_settings_screen.dart';
import 'package:quick_notes/views/screens/home_screen.dart';
import 'package:quick_notes/views/screens/login_screen.dart';

class _ThrowingIdentityService implements UserIdentityService {
  final Object errorToThrow;
  final UserIdentityService _delegate = UserIdentityService();
  int callCount = 0;

  _ThrowingIdentityService(this.errorToThrow);

  @override
  void setRepositoryForTesting(UserIdentityRepository repository) {
    _delegate.setRepositoryForTesting(repository);
  }

  @override
  Future<String> getOrCreateCanonicalUser({
    required String provider,
    required String providerUserId,
    String? email,
    String? displayName,
    String? photoUrl,
  }) async {
    callCount++;
    throw errorToThrow;
  }

  @override
  Future<IdentityLinkResult> linkGoogleIdentityToActiveUser({
    required String activeUserId,
    required String googleId,
    String? email,
    String? displayName,
    String? photoUrl,
  }) {
    return _delegate.linkGoogleIdentityToActiveUser(
      activeUserId: activeUserId,
      googleId: googleId,
      email: email,
      displayName: displayName,
      photoUrl: photoUrl,
    );
  }
}

class _FailingHydrationUserRepository implements UserRepository {
  final UserRepository _delegate;
  final SessionManager _sessionManager;
  final String failForUserId;
  bool failTriggered = false;
  String? sessionActiveIdWhenSaveUserFailed;

  _FailingHydrationUserRepository({
    required UserRepository delegate,
    required SessionManager sessionManager,
    required this.failForUserId,
  })  : _delegate = delegate,
        _sessionManager = sessionManager;

  @override
  CurrentUser? get currentUser => _delegate.currentUser;

  @override
  Future<void> saveUser(CurrentUser user) async {
    if (user.id == failForUserId) {
      failTriggered = true;
      sessionActiveIdWhenSaveUserFailed = _sessionManager.activeUserId;
      throw StateError('Simulated hydration write failure for ${user.id}');
    }
    return _delegate.saveUser(user);
  }

  @override
  Future<CurrentUser?> getUserById(String id) => _delegate.getUserById(id);

  @override
  Future<CurrentUser?> restoreActiveSession() =>
      _delegate.restoreActiveSession();

  @override
  Future<bool> hasCompletedProfile() => _delegate.hasCompletedProfile();

  @override
  void clearActiveUser() => _delegate.clearActiveUser();
}

class _ScriptedAuthService implements AuthenticationService {
  final List<AuthResult> _queue = [];
  int signInCount = 0;
  int signOutCount = 0;

  void enqueue(AuthResult result) => _queue.add(result);

  @override
  GoogleSignIn get googleSignIn => GoogleSignIn.instance;

  @override
  GoogleSignInAccount? get currentAccount => null;

  @override
  Future<void> ensureInitialized({
    String? clientId,
    String? serverClientId,
  }) async {}

  @override
  Future<void> signOut() async {
    signOutCount++;
  }

  @override
  Future<AuthResult> signInWithGoogle() async {
    signInCount++;
    if (_queue.isEmpty) {
      return AuthResult.cancelled();
    }
    return _queue.removeAt(0);
  }
}

class _FakeRecoveryDetector implements FirstRunRecoveryDetector {
  FirstRunRecoveryResult result;
  int checkCount = 0;

  _FakeRecoveryDetector(this.result);

  @override
  Future<FirstRunRecoveryResult> checkEligibility({
    String? overrideUserId,
    String? overrideProviderUserIdHash,
    SessionType? overrideSessionType,
  }) async {
    checkCount++;
    return result;
  }
}

class _SpyBackgroundWorkScheduler implements BackgroundWorkScheduler {
  final List<String> registeredUniqueNames = [];
  final List<Map<String, dynamic>?> registeredInputs = [];
  final List<String> cancelledUniqueNames = [];

  @override
  Future<void> initialize(Function callbackDispatcher) async {}

  @override
  Future<void> registerOneOffTask(
    String uniqueName,
    String taskName, {
    String? tag,
    ExistingWorkPolicy? existingWorkPolicy,
    Duration? initialDelay,
    Constraints? constraints,
    BackoffPolicy? backoffPolicy,
    Duration? backoffPolicyDelay,
    Map<String, dynamic>? inputData,
  }) async {
    registeredUniqueNames.add(uniqueName);
    registeredInputs.add(inputData);
  }

  @override
  Future<void> cancelByUniqueName(String uniqueName) async {
    cancelledUniqueNames.add(uniqueName);
  }

  @override
  Future<void> cancelAll() async {}

  @override
  Future<bool> isScheduledByUniqueName(String uniqueName) async =>
      registeredUniqueNames.contains(uniqueName) &&
      !cancelledUniqueNames.contains(uniqueName);
}

class _SpyAutoBackupCoordinator extends AutoBackupCoordinator {
  int runCount = 0;
  String? lastTargetUserId;

  @override
  Future<AutoBackupResult> runBackupIfDue({String? targetUserId}) async {
    runCount++;
    lastTargetUserId = targetUserId;
    return AutoBackupResult.skipped('test');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final Map<String, dynamic> widgetStorage = {};
  final List<Map<String, dynamic>> widgetCallLog = [];
  final Map<String, String> secureStorageMap = {};

  late SqliteUserIdentityRepository identityRepo;
  late UserIdentityService identityService;
  late SessionManager sessionManager;
  late UserRepository userRepository;
  late SqliteNotesRepository notesRepo;
  late SqliteFoldersRepository foldersRepo;
  late SqliteTasksRepository tasksRepo;

  setUpAll(() async {
    GoogleFonts.config.allowRuntimeFetching = false;
    late final MessageHandler fontHandler;
    fontHandler = (ByteData? message) async {
      if (message == null) return null;
      final list = message.buffer
          .asUint8List(message.offsetInBytes, message.lengthInBytes);
      final key = utf8.decode(list);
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

    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async => '.',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall methodCall) async {
        final args = methodCall.arguments as Map<dynamic, dynamic>?;
        final key = args?['key'] as String?;
        if (methodCall.method == 'write' && key != null) {
          secureStorageMap[key] = args?['value'] as String? ?? '';
        } else if (methodCall.method == 'read' && key != null) {
          return secureStorageMap[key];
        } else if (methodCall.method == 'delete' && key != null) {
          secureStorageMap.remove(key);
        }
        return null;
      },
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('home_widget'),
      (MethodCall methodCall) async {
        if (methodCall.method == 'saveWidgetData') {
          final args = Map<String, dynamic>.from(methodCall.arguments as Map);
          widgetCallLog.add(args);
          widgetStorage[args['id'] as String] = args['data'];
          return true;
        } else if (methodCall.method == 'getWidgetData') {
          final args = Map<String, dynamic>.from(methodCall.arguments as Map);
          return widgetStorage[args['id'] as String];
        } else if (methodCall.method == 'updateWidget') {
          return true;
        }
        return null;
      },
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      const EventChannel('home_widget/updates'),
      MockStreamHandler.inline(onListen: (arguments, events) {}),
    );

    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    widgetStorage.clear();
    widgetCallLog.clear();
    secureStorageMap.clear();
    WidgetDataAdapter.instance.resetForTesting();

    final db = await DatabaseService.instance.database;
    await db.delete('users');
    await db.delete('user_identities');
    await db.delete('user_profiles');
    await db.delete('notes');
    await db.delete('folders');
    await db.delete('tasks');
    await db.delete('sync_outbox');

    identityRepo = SqliteUserIdentityRepository();
    identityService = UserIdentityService();
    identityService.setRepositoryForTesting(identityRepo);
    sessionManager = SessionManager();
    await sessionManager.init();
    await sessionManager.clearSession();
    await sessionManager.setOnboardingCompleted();
    userRepository = UserRepository();
    userRepository.clearActiveUser();
    notesRepo = SqliteNotesRepository();
    foldersRepo = SqliteFoldersRepository();
    tasksRepo = SqliteTasksRepository();
  });

  Future<String> seedOfflineUserA({
    String displayName = 'Offline Alpha',
    String noteTitle = 'Alpha Secret Note',
    String folderName = 'Alpha Folder',
    String taskTitle = 'Alpha Task',
  }) async {
    final offlineUser = await LocalProfileService().createOfflineProfile();
    final userId = offlineUser.id;
    final now = DateTime.now();
    final nowIso = now.toIso8601String();
    final db = await DatabaseService.instance.database;

    await db.insert('users', {
      'id': userId,
      'isOffline': 1,
      'createdAt': nowIso,
      'updatedAt': nowIso,
    });
    await db.insert('user_profiles', {
      'userId': userId,
      'displayName': displayName,
      'email': 'offline@local.quicknotes',
      'photoUrl': null,
      'usesGooglePhoto': 0,
      'profileVersion': 1,
      'createdAt': nowIso,
      'updatedAt': nowIso,
    });

    await sessionManager.saveSession(
      userId: userId,
      sessionType: SessionType.offline,
    );
    await userRepository.hydrateActiveUser(
      userId: userId,
      sessionType: SessionType.offline,
      displayNameHint: displayName,
    );

    final folder = Folder(
      id: const Uuid().v4(),
      userId: userId,
      name: folderName,
      createdAt: now,
      updatedAt: now,
    );
    await foldersRepo.insertFolder(folder);

    await notesRepo.insertNote(Note(
      id: const Uuid().v4(),
      userId: userId,
      title: noteTitle,
      content: 'Alpha body content',
      tags: const ['alphaTag'],
      attachments: const [],
      colorValue: 0xFFFFFFFF,
      folderId: folder.id,
      isPinned: true,
      isLocked: false,
      createdAt: now,
      updatedAt: now,
    ));

    await tasksRepo.insertTask(TaskItem(
      id: const Uuid().v4(),
      userId: userId,
      title: taskTitle,
      dueDate: now.add(const Duration(hours: 2)),
      priority: 'High',
      reminderTime: now.add(const Duration(hours: 1)),
      reminderEnabled: true,
      reminderMode: ReminderMode.alarm,
      createdAt: now,
      updatedAt: now,
    ));

    return userId;
  }

  Future<String> seedGoogleUser({
    required String googleId,
    required String email,
    required String displayName,
    required String noteTitle,
    required String folderName,
    required String taskTitle,
    bool createProfile = true,
  }) async {
    final userId = await identityService.getOrCreateCanonicalUser(
      provider: 'google',
      providerUserId: googleId,
      email: email,
      displayName: displayName,
    );

    final db = await DatabaseService.instance.database;
    if (!createProfile) {
      await db.delete('user_profiles', where: 'userId = ?', whereArgs: [userId]);
    }

    // Temporarily switch session to seed userId's SQLite rows via repositories
    final prevUserId = sessionManager.activeUserId;
    final prevType = sessionManager.activeSessionType;
    await sessionManager.saveSession(
      userId: userId,
      sessionType: SessionType.google,
    );

    final now = DateTime.now();
    final folder = Folder(
      id: const Uuid().v4(),
      userId: userId,
      name: folderName,
      createdAt: now,
      updatedAt: now,
    );
    await foldersRepo.insertFolder(folder);

    await notesRepo.insertNote(Note(
      id: const Uuid().v4(),
      userId: userId,
      title: noteTitle,
      content: 'Body for $displayName',
      tags: const ['betaTag'],
      attachments: const [],
      colorValue: 0xFFFFFFFF,
      folderId: folder.id,
      isPinned: true,
      createdAt: now,
      updatedAt: now,
    ));

    await tasksRepo.insertTask(TaskItem(
      id: const Uuid().v4(),
      userId: userId,
      title: taskTitle,
      dueDate: now.add(const Duration(hours: 3)),
      priority: 'Medium',
      reminderTime: now.add(const Duration(hours: 2)),
      reminderEnabled: true,
      reminderMode: ReminderMode.alarm,
      createdAt: now,
      updatedAt: now,
    ));

    if (prevUserId != null && prevUserId.isNotEmpty) {
      await sessionManager.saveSession(
        userId: prevUserId,
        sessionType: prevType,
      );
    } else {
      await sessionManager.clearSession();
    }

    return userId;
  }

  group('P1 Account Switch Lifecycle & Isolation Test Matrix', () {
    test(
      'Test 1, 11 & 12: Offline A -> conflicting Google B clears A providers, widget snapshots, vault state, background jobs, and loads B only',
      () async {
        final userAId = await seedOfflineUserA();
        final userBId = await seedGoogleUser(
          googleId: 'google_b_uid_1',
          email: 'userb@gmail.com',
          displayName: 'Beta User',
          noteTitle: 'Beta Note Only',
          folderName: 'Beta Folder',
          taskTitle: 'Beta Task Only',
        );

        final schedulerSpy = _SpyBackgroundWorkScheduler();
        final autoBackupScheduler = AutoBackupScheduler(
          scheduler: schedulerSpy,
          isAndroid: true,
        );
        final backupSettingsRepo = AutoBackupSettingsRepository();
        await backupSettingsRepo.saveConfig(AutoBackupConfig(
          userId: userBId,
          frequency: AutoBackupFrequency.daily,
          enabledAt: DateTime.now().subtract(const Duration(days: 2)),
        ));

        final notesProvider = NotesProvider(
          notesRepository: notesRepo,
          foldersRepository: foldersRepo,
        );
        final tasksProvider = TasksProvider(
          engine: TaskEngine(
            repository: tasksRepo,
            scheduler: LoggingReminderScheduler(),
          ),
        );

        await notesProvider.loadFolders();
        await notesProvider.loadNotes();
        await tasksProvider.loadTasks();
        await RecentSearchesService.instance.addSearch('alpha query');

        // Explicitly unlock Vault under User A before switching so Test 1
        // proves a real TRUE -> FALSE vault lock reset across A -> B.
        final unlocked = await notesProvider.unlockVault('1234');
        expect(unlocked, isTrue);
        expect(notesProvider.isVaultUnlocked, isTrue);

        expect(notesProvider.notes.map((n) => n.title), contains('Alpha Secret Note'));
        expect(notesProvider.folders.map((f) => f.name), contains('Alpha Folder'));
        expect(tasksProvider.tasks.map((t) => t.title), contains('Alpha Task'));

        final authService = _ScriptedAuthService()
          ..enqueue(
            AuthResult.success(
              user: CurrentUser(
                id: 'google_b_uid_1',
                email: 'userb@gmail.com',
                displayName: 'Beta User',
                sessionType: SessionType.google,
                isOffline: false,
                createdAt: DateTime.now(),
              ),
              accessToken: 'legacy_access_should_not_persist',
              idToken: 'legacy_id_should_not_persist',
            ),
          );

        final controller = AccountController(
          authService: authService,
          userIdentityService: identityService,
          sessionManager: sessionManager,
          userRepository: userRepository,
          recoveryDetector: _FakeRecoveryDetector(
            const FirstRunRecoveryResult.noRecoveryRequired(),
          ),
          autoBackupScheduler: autoBackupScheduler,
        );

        final linkResult = await controller.signInWithGoogle();
        expect(linkResult.action, equals(AccountLinkAction.conflict));
        expect(controller.state, equals(AccountUiState.conflict));

        final switchResult = await controller.executeConflictSwitch(
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );
        expect(switchResult.action, equals(AccountSwitchAction.switchedToHome));
        expect(switchResult.recoveryResolved, isTrue);

        // Identity & no token persistence
        expect(sessionManager.activeUserId, equals(userBId));
        expect(sessionManager.isAuthenticated, isTrue);
        expect(userRepository.currentUser?.id, equals(userBId));
        expect(userRepository.currentUser?.displayName, equals('Beta User'));
        expect(await sessionManager.getAccessToken(), isNull);
        expect(await sessionManager.getIdToken(), isNull);

        // Provider isolation
        expect(notesProvider.notes.map((n) => n.title), equals(['Beta Note Only']));
        expect(notesProvider.folders.map((f) => f.name), equals(['Beta Folder']));
        expect(tasksProvider.tasks.map((t) => t.title), equals(['Beta Task Only']));
        expect(notesProvider.isVaultUnlocked, isFalse);
        expect(await RecentSearchesService.instance.load(), isEmpty);

        // SQLite ownership isolation: new note/task belong to B; stale A note cannot be mutated under B
        await notesProvider.addNote(
          title: 'Created By B',
          content: 'B content',
          colorIndex: 0,
          tags: const [],
          attachments: const [],
        );
        final bNotes = await notesRepo.getNotes();
        expect(bNotes.any((n) => n.title == 'Created By B' && n.userId == userBId), isTrue);

        await sessionManager.saveSession(
          userId: userAId,
          sessionType: SessionType.offline,
        );
        final aNoteToTarget = (await notesRepo.getNotes()).first;
        await sessionManager.saveSession(
          userId: userBId,
          sessionType: SessionType.google,
        );

        await expectLater(
          () => notesRepo.updateNote(aNoteToTarget.copyWith(title: 'Hijacked')),
          throwsA(isA<OwnershipException>()),
        );

        // Test 11: Widget snapshot cleared A and synced B only
        final snapshotJson = widgetStorage['quicknotes_notes_catalog'] as String?;
        expect(snapshotJson, isNotNull);
        expect(snapshotJson!, contains('Beta Note Only'));
        expect(snapshotJson, isNot(contains('Alpha Secret Note')));
        expect(
          widgetCallLog.any((call) =>
              call['id'] == 'quicknotes_notes_catalog' && call['data'] == '[]'),
          isTrue,
        );

        // Test 12: A's WorkManager job cancelled & B's scheduled
        expect(
          schedulerSpy.cancelledUniqueNames,
          contains(AutoBackupScheduler.uniqueTaskNameForUser(userAId)),
        );
        expect(
          schedulerSpy.registeredUniqueNames,
          contains(AutoBackupScheduler.uniqueTaskNameForUser(userBId)),
        );

        // Verify A's SQLite rows remain intact
        await sessionManager.saveSession(
          userId: userAId,
          sessionType: SessionType.offline,
        );
        final aNotes = await notesRepo.getNotes();
        expect(aNotes.map((n) => n.title), contains('Alpha Secret Note'));

        notesProvider.dispose();
        tasksProvider.dispose();
      },
    );

    test(
      'Test 2: Missing cached B profile in SharedPreferences does not retain User A',
      () async {
        await seedOfflineUserA(displayName: 'Alpha Cached');
        final userBId = await seedGoogleUser(
          googleId: 'google_b_missing_prefs',
          email: 'missingprefs@gmail.com',
          displayName: 'SQLite Beta Name',
          noteTitle: 'B Note',
          folderName: 'B Folder',
          taskTitle: 'B Task',
        );

        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('user_profile_$userBId');
        expect(userRepository.currentUser?.displayName, equals('Alpha Cached'));

        // Direct getUserById must clear stale A even if prefs missing
        final missingCached = await userRepository.getUserById(userBId);
        expect(missingCached, isNull);
        expect(userRepository.currentUser, isNull);

        // hydrateActiveUser must hydrate B from SQLite user_profiles, never A
        final hydrated = await userRepository.hydrateActiveUser(
          userId: userBId,
          sessionType: SessionType.google,
        );
        expect(hydrated.id, equals(userBId));
        expect(hydrated.displayName, equals('SQLite Beta Name'));
        expect(hydrated.email, equals('missingprefs@gmail.com'));
        expect(userRepository.currentUser?.id, equals(userBId));
        expect(prefs.getString('profile_username'), equals('SQLite Beta Name'));
      },
    );

    test(
      'Test 3, 4 & 5: Post-switch recovery evaluation handles established, eligible, and detectionFailed cleanly',
      () async {
        await seedOfflineUserA();
        final userBId = await seedGoogleUser(
          googleId: 'google_b_rec_states',
          email: 'recstates@gmail.com',
          displayName: 'Recovery Beta',
          noteTitle: 'B Note',
          folderName: 'B Folder',
          taskTitle: 'B Task',
        );

        final authService = _ScriptedAuthService()
          ..enqueue(AuthResult.success(
            user: CurrentUser(
              id: 'google_b_rec_states',
              email: 'recstates@gmail.com',
              displayName: 'Recovery Beta',
              sessionType: SessionType.google,
              isOffline: false,
              createdAt: DateTime.now(),
            ),
          ));

        // Case 5: detectionFailed -> opens Home/Profile safely WITHOUT establishing session_established_B
        final failedDetector = _FakeRecoveryDetector(
          const FirstRunRecoveryResult.detectionFailed(
            failureReason: 'Network unavailable',
          ),
        );
        final controllerFailed = AccountController(
          authService: authService,
          userIdentityService: identityService,
          sessionManager: sessionManager,
          userRepository: userRepository,
          recoveryDetector: failedDetector,
        );

        await controllerFailed.signInWithGoogle();
        final failedSwitch = await controllerFailed.executeConflictSwitch();
        expect(failedSwitch.action, equals(AccountSwitchAction.switchedToHome));
        expect(failedSwitch.recoveryResolved, isFalse);
        expect(sessionManager.hasEstablishedSession, isFalse);

        // Cold launch retry via SplashController re-runs detector!
        final coldBackup = RemoteBackupMetadata(
          remoteFileId: 'file_b_1',
          fileName: 'backup.qnb',
          createdAt: DateTime.now(),
          fileSizeBytes: 1024,
          backupId: 'bkp_1',
          appVersion: '1.1.8',
          noteCount: 3,
          folderCount: 1,
          taskCount: 1,
          attachmentCount: 0,
          providerUserIdHash: 'hash_b',
          sha256Checksum: '0' * 64,
          formatVersion: 1,
          databaseSchemaVersion: 18,
        );
        final coldDetector = _FakeRecoveryDetector(
          FirstRunRecoveryResult.eligibleEmptyLocal(
            localSummary: const LocalDataSummary.empty(),
            recommendedBackup: coldBackup,
            eligibleBackups: [coldBackup],
          ),
        );
        final splash = SplashController(
          sessionManager: sessionManager,
          userRepository: userRepository,
          recoveryDetector: coldDetector,
        );
        final coldDest = await splash.initializeAndDetermineDestination(
          minDisplayDuration: Duration.zero,
        );
        expect(coldDest, equals(SplashDestination.recovery));
        expect(coldDetector.checkCount, equals(1));

        // Case 4: Conflict switch with eligible backup -> navigateToRecovery immediately
        await seedOfflineUserA();
        authService.enqueue(AuthResult.success(
          user: CurrentUser(
            id: 'google_b_rec_states',
            email: 'recstates@gmail.com',
            displayName: 'Recovery Beta',
            sessionType: SessionType.google,
            isOffline: false,
            createdAt: DateTime.now(),
          ),
        ));
        final eligibleBackup = RemoteBackupMetadata(
          remoteFileId: 'file_b_2',
          fileName: 'backup2.qnb',
          createdAt: DateTime.now(),
          fileSizeBytes: 2048,
          backupId: 'bkp_2',
          appVersion: '1.1.8',
          noteCount: 5,
          folderCount: 2,
          taskCount: 2,
          attachmentCount: 0,
          providerUserIdHash: 'hash_b',
          sha256Checksum: '0' * 64,
          formatVersion: 1,
          databaseSchemaVersion: 18,
        );
        final eligibleDetector = _FakeRecoveryDetector(
          FirstRunRecoveryResult.eligibleConflictLocal(
            localSummary: const LocalDataSummary(
              noteCount: 1,
              folderCount: 1,
              taskCount: 1,
            ),
            recommendedBackup: eligibleBackup,
            eligibleBackups: [eligibleBackup],
          ),
        );
        final controllerEligible = AccountController(
          authService: authService,
          userIdentityService: identityService,
          sessionManager: sessionManager,
          userRepository: userRepository,
          recoveryDetector: eligibleDetector,
        );
        await controllerEligible.signInWithGoogle();
        final eligibleSwitch = await controllerEligible.executeConflictSwitch();
        expect(eligibleSwitch.action, equals(AccountSwitchAction.navigateToRecovery));
        expect(eligibleSwitch.recoveryResult?.isEligible, isTrue);

        // Case 3: B has already established session -> skips recovery detector
        await sessionManager.markSessionEstablished(userId: userBId);
        await seedOfflineUserA();
        authService.enqueue(AuthResult.success(
          user: CurrentUser(
            id: 'google_b_rec_states',
            email: 'recstates@gmail.com',
            displayName: 'Recovery Beta',
            sessionType: SessionType.google,
            isOffline: false,
            createdAt: DateTime.now(),
          ),
        ));
        final skippedDetector = _FakeRecoveryDetector(
          const FirstRunRecoveryResult.noRecoveryRequired(),
        );
        final controllerEstablished = AccountController(
          authService: authService,
          userIdentityService: identityService,
          sessionManager: sessionManager,
          userRepository: userRepository,
          recoveryDetector: skippedDetector,
        );
        await controllerEstablished.signInWithGoogle();
        final establishedSwitch = await controllerEstablished.executeConflictSwitch();
        expect(establishedSwitch.action, equals(AccountSwitchAction.switchedToHome));
        expect(establishedSwitch.recoveryResolved, isTrue);
        expect(skippedDetector.checkCount, equals(0));
      },
    );

    test(
      'Test 6: Offline A -> Google B without conflict remains in-place linking and preserves A providers',
      () async {
        final userAId = await seedOfflineUserA(
          noteTitle: 'Offline Kept Note',
          folderName: 'Offline Kept Folder',
          taskTitle: 'Offline Kept Task',
        );

        final notesProvider = NotesProvider(
          notesRepository: notesRepo,
          foldersRepository: foldersRepo,
        );
        final tasksProvider = TasksProvider(
          engine: TaskEngine(
            repository: tasksRepo,
            scheduler: LoggingReminderScheduler(),
          ),
        );
        await notesProvider.loadFolders();
        await notesProvider.loadNotes();
        await tasksProvider.loadTasks();

        final authService = _ScriptedAuthService()
          ..enqueue(AuthResult.success(
            user: CurrentUser(
              id: 'brand_new_google_uid',
              email: 'newgoogle@gmail.com',
              displayName: 'Brand New Google',
              sessionType: SessionType.google,
              isOffline: false,
              createdAt: DateTime.now(),
            ),
          ));

        final controller = AccountController(
          authService: authService,
          userIdentityService: identityService,
          sessionManager: sessionManager,
          userRepository: userRepository,
          recoveryDetector: _FakeRecoveryDetector(
            const FirstRunRecoveryResult.noRecoveryRequired(),
          ),
        );

        final result = await controller.signInWithGoogle();
        expect(result.action, equals(AccountLinkAction.success));
        expect(sessionManager.activeUserId, equals(userAId));
        expect(sessionManager.isAuthenticated, isTrue);
        expect(notesProvider.notes.map((n) => n.title), contains('Offline Kept Note'));
        expect(tasksProvider.tasks.map((t) => t.title), contains('Offline Kept Task'));

        notesProvider.dispose();
        tasksProvider.dispose();
      },
    );

    test(
      'Test 7, 8, 9 & 10: Google A -> Google B -> Google A -> Cancel -> Sign Out lifecycle',
      () async {
        final userAId = await seedGoogleUser(
          googleId: 'google_a_uid',
          email: 'usera@gmail.com',
          displayName: 'Google Alpha',
          noteTitle: 'Google A Note',
          folderName: 'Google A Folder',
          taskTitle: 'Google A Task',
        );
        final userBId = await seedGoogleUser(
          googleId: 'google_b_uid',
          email: 'userb@gmail.com',
          displayName: 'Google Beta',
          noteTitle: 'Google B Note',
          folderName: 'Google B Folder',
          taskTitle: 'Google B Task',
        );

        await sessionManager.saveSession(
          userId: userAId,
          sessionType: SessionType.google,
        );
        await userRepository.hydrateActiveUser(
          userId: userAId,
          sessionType: SessionType.google,
        );

        final notesProvider = NotesProvider(
          notesRepository: notesRepo,
          foldersRepository: foldersRepo,
        );
        final tasksProvider = TasksProvider(
          engine: TaskEngine(
            repository: tasksRepo,
            scheduler: LoggingReminderScheduler(),
          ),
        );
        await notesProvider.loadFolders();
        await notesProvider.loadNotes();
        await tasksProvider.loadTasks();

        final authService = _ScriptedAuthService()
          // 1. Switch Google A -> Google B
          ..enqueue(AuthResult.success(
            user: CurrentUser(
              id: 'google_b_uid',
              email: 'userb@gmail.com',
              displayName: 'Google Beta',
              sessionType: SessionType.google,
              isOffline: false,
              createdAt: DateTime.now(),
            ),
          ))
          // 2. Switch Google B -> Google A
          ..enqueue(AuthResult.success(
            user: CurrentUser(
              id: 'google_a_uid',
              email: 'usera@gmail.com',
              displayName: 'Google Alpha',
              sessionType: SessionType.google,
              isOffline: false,
              createdAt: DateTime.now(),
            ),
          ))
          // 3. Switch Google A -> Google B
          ..enqueue(AuthResult.success(
            user: CurrentUser(
              id: 'google_b_uid',
              email: 'userb@gmail.com',
              displayName: 'Google Beta',
              sessionType: SessionType.google,
              isOffline: false,
              createdAt: DateTime.now(),
            ),
          ))
          // 4. Switch cancelled after signOut
          ..enqueue(AuthResult.cancelled());

        final controller = AccountController(
          authService: authService,
          userIdentityService: identityService,
          sessionManager: sessionManager,
          userRepository: userRepository,
          recoveryDetector: _FakeRecoveryDetector(
            const FirstRunRecoveryResult.noRecoveryRequired(),
          ),
        );

        // A -> B
        final rAB = await controller.switchGoogleAccount(
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );
        expect(rAB.action, equals(AccountSwitchAction.switchedToHome));
        expect(sessionManager.activeUserId, equals(userBId));
        expect(notesProvider.notes.map((n) => n.title), equals(['Google B Note']));
        expect(tasksProvider.tasks.map((t) => t.title), equals(['Google B Task']));

        // B -> A
        final rBA = await controller.switchGoogleAccount(
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );
        expect(rBA.action, equals(AccountSwitchAction.switchedToHome));
        expect(sessionManager.activeUserId, equals(userAId));
        expect(notesProvider.notes.map((n) => n.title), equals(['Google A Note']));
        expect(tasksProvider.tasks.map((t) => t.title), equals(['Google A Task']));

        // A -> B again (Test 10 repeated switching)
        final rAB2 = await controller.switchGoogleAccount(
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );
        expect(rAB2.action, equals(AccountSwitchAction.switchedToHome));
        expect(sessionManager.activeUserId, equals(userBId));
        expect(notesProvider.notes.map((n) => n.title), equals(['Google B Note']));

        // Test 9: Sign Out B -> clears session/providers/prefs, preserves SQLite data
        final signOutRes = await controller.signOut(
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );
        expect(signOutRes.action, equals(AccountSignOutAction.signedOut));
        expect(sessionManager.isLoggedIn, isFalse);
        expect(userRepository.currentUser, isNull);
        expect(notesProvider.notes, isEmpty);
        expect(notesProvider.folders, isEmpty);
        expect(tasksProvider.tasks, isEmpty);

        // Local SQLite data for B is still preserved on disk
        await sessionManager.saveSession(
          userId: userBId,
          sessionType: SessionType.google,
        );
        expect((await notesRepo.getNotes()).map((n) => n.title), contains('Google B Note'));

        // Test 8: Picker cancelled during Google switch leaves clean signed-out state (no split brain)
        final cancelRes = await controller.switchGoogleAccount(
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );
        expect(cancelRes.action, equals(AccountSwitchAction.cancelledAndSignedOut));
        expect(sessionManager.isLoggedIn, isFalse);
        expect(notesProvider.notes, isEmpty);

        notesProvider.dispose();
        tasksProvider.dispose();
      },
    );

    test(
      'Test 12b: Background AutoBackup worker aborts when scheduledUserId != activeUserId',
      () async {
        await sessionManager.saveSession(
          userId: 'user_b_active',
          sessionType: SessionType.google,
        );
        final spyCoord = _SpyAutoBackupCoordinator();
        final executed = await executeAutoBackupTask(
          taskName: autoBackupTaskName,
          inputData: {'userId': 'user_a_stale'},
          coordinator: spyCoord,
          sessionManager: sessionManager,
        );
        expect(executed, isTrue);
        expect(spyCoord.runCount, equals(0));
      },
    );

    testWidgets(
      'Test 1b & 9b: HomeScreen -> Settings -> AccountSettingsScreen conflict switch replaces old HomeScreen / IndexedStack completely',
      (tester) async {
        late String userBId;
        await tester.runAsync(() async {
          await seedOfflineUserA(
            displayName: 'Alpha Home',
            noteTitle: 'Alpha Home Note',
            folderName: 'Alpha Folder',
            taskTitle: 'Alpha Home Task',
          );
          userBId = await seedGoogleUser(
            googleId: 'google_nav_b',
            email: 'navb@gmail.com',
            displayName: 'Beta Home',
            noteTitle: 'Beta Home Note',
            folderName: 'Beta Folder',
            taskTitle: 'Beta Home Task',
          );
        });

        final notesProvider = NotesProvider(
          notesRepository: notesRepo,
          foldersRepository: foldersRepo,
        );
        final tasksProvider = TasksProvider(
          engine: TaskEngine(
            repository: tasksRepo,
            scheduler: LoggingReminderScheduler(),
          ),
        );
        addTearDown(() {
          notesProvider.dispose();
          tasksProvider.dispose();
        });

        final authService = _ScriptedAuthService()
          ..enqueue(AuthResult.success(
            user: CurrentUser(
              id: 'google_nav_b',
              email: 'navb@gmail.com',
              displayName: 'Beta Home',
              sessionType: SessionType.google,
              isOffline: false,
              createdAt: DateTime.now(),
            ),
          ));

        final accountController = AccountController(
          authService: authService,
          userIdentityService: identityService,
          sessionManager: sessionManager,
          userRepository: userRepository,
          recoveryDetector: _FakeRecoveryDetector(
            const FirstRunRecoveryResult.noRecoveryRequired(),
          ),
        );

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider(create: (_) => SettingsProvider()),
              ChangeNotifierProvider.value(value: notesProvider),
              ChangeNotifierProvider.value(value: tasksProvider),
            ],
            child: const MaterialApp(
              home: HomeScreen(),
            ),
          ),
        );
        for (int i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 40));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          });
          if (!notesProvider.isLoading && notesProvider.notes.isNotEmpty) {
            break;
          }
        }
        for (int i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.byType(HomeScreen), findsOneWidget);
        final oldHomeState = tester.state(find.byType(HomeScreen));
        expect(find.textContaining('Alpha', skipOffstage: false), findsWidgets);

        // Push AccountSettingsScreen over HomeScreen (simulating Settings -> Account)
        final homeContext = tester.element(find.byType(HomeScreen));
        Navigator.of(homeContext).push(
          MaterialPageRoute<void>(
            builder: (_) => AccountSettingsScreen(controller: accountController),
          ),
        );
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        await tester.tap(find.text('Sign in with Google'));
        for (int i = 0; i < 25; i++) {
          await tester.pump(const Duration(milliseconds: 40));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          });
          if (!accountController.isBusy &&
              find.text('Switch account?').evaluate().isNotEmpty) {
            break;
          }
        }
        for (int i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(find.text('Switch account?'), findsOneWidget);

        await tester.tap(find.text('Switch Account'));
        for (int i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 40));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 30));
          });
          if (!accountController.isBusy &&
              find.byType(HomeScreen).evaluate().isNotEmpty &&
              !notesProvider.isLoading) {
            break;
          }
        }
        for (int i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        // Old A HomeScreen & AccountSettingsScreen are discarded; fresh B HomeScreen is root
        expect(sessionManager.activeUserId, equals(userBId));
        expect(find.byType(HomeScreen), findsOneWidget);
        expect(identical(tester.state(find.byType(HomeScreen)), oldHomeState), isFalse);
        expect(find.byType(AccountSettingsScreen), findsNothing);
        expect(find.textContaining('Alpha', skipOffstage: false), findsNothing);
        expect(find.textContaining('Beta', skipOffstage: false), findsWidgets);
        expect(notesProvider.notes.map((n) => n.title), equals(['Beta Home Note']));
        expect(tasksProvider.tasks.map((t) => t.title), equals(['Beta Home Task']));
        expect(Navigator.of(tester.element(find.byType(HomeScreen))).canPop(), isFalse);
      },
    );

    testWidgets(
      'Issue A: Google A -> B switch auth failure after sign-out fails closed to LoginScreen root and leaves A unreachable',
      (tester) async {
        await tester.runAsync(() async {
          final userAId = await seedGoogleUser(
            googleId: 'google_fail_a',
            email: 'googlea@gmail.com',
            displayName: 'Alpha Google',
            noteTitle: 'Alpha Google Note',
            folderName: 'Alpha Folder',
            taskTitle: 'Alpha Google Task',
          );
          await sessionManager.saveSession(
            userId: userAId,
            sessionType: SessionType.google,
          );
          await sessionManager.markSessionEstablished();
          await userRepository.hydrateActiveUser(
            userId: userAId,
            sessionType: SessionType.google,
            emailHint: 'googlea@gmail.com',
            displayNameHint: 'Alpha Google',
          );
          await RecentSearchesService.instance.addSearch('google a search');
        });

        final notesProvider = NotesProvider(
          notesRepository: notesRepo,
          foldersRepository: foldersRepo,
        );
        final tasksProvider = TasksProvider(
          engine: TaskEngine(
            repository: tasksRepo,
            scheduler: LoggingReminderScheduler(),
          ),
        );
        addTearDown(() {
          notesProvider.dispose();
          tasksProvider.dispose();
        });

        final authService = _ScriptedAuthService()
          ..enqueue(AuthResult.failure('Google Sign-In failed for B'));

        final accountController = AccountController(
          authService: authService,
          userIdentityService: identityService,
          sessionManager: sessionManager,
          userRepository: userRepository,
        );

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider(create: (_) => SettingsProvider()),
              ChangeNotifierProvider.value(value: notesProvider),
              ChangeNotifierProvider.value(value: tasksProvider),
            ],
            child: const MaterialApp(
              home: HomeScreen(),
            ),
          ),
        );
        for (int i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 40));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          });
          if (!notesProvider.isLoading && notesProvider.notes.isNotEmpty) {
            break;
          }
        }
        for (int i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.byType(HomeScreen), findsOneWidget);
        expect(find.textContaining('Alpha Google', skipOffstage: false),
            findsWidgets);

        final homeContext = tester.element(find.byType(HomeScreen));
        Navigator.of(homeContext).push(
          MaterialPageRoute<void>(
            builder: (_) => AccountSettingsScreen(controller: accountController),
          ),
        );
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        await tester.tap(find.text('Switch Account'));
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(find.text('Switch account?'), findsOneWidget);

        await tester.tap(find.text('Switch Account').last);
        for (int i = 0; i < 200; i++) {
          await tester.pump(const Duration(milliseconds: 10));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          });
          if (!accountController.isBusy &&
              find.byType(LoginScreen).evaluate().isNotEmpty) {
            break;
          }
        }
        for (int i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(accountController.isBusy, isFalse);
        expect(authService.signOutCount, greaterThanOrEqualTo(1));
        expect(sessionManager.isLoggedIn, isFalse);
        expect(sessionManager.activeUserId, isNull);
        expect(userRepository.currentUser, isNull);
        expect(notesProvider.notes, isEmpty);
        expect(tasksProvider.tasks, isEmpty);
        expect(
          await tester.runAsync(() => RecentSearchesService.instance.load()),
          isEmpty,
        );
        expect(
          widgetStorage['quicknotes_notes_catalog'],
          anyOf(isNull, equals('[]')),
        );

        expect(find.byType(LoginScreen), findsOneWidget);
        expect(find.byType(HomeScreen), findsNothing);
        expect(find.byType(AccountSettingsScreen), findsNothing);
        expect(find.textContaining('Alpha Google', skipOffstage: false),
            findsNothing);
        expect(find.text('Google Sign-In failed for B'), findsOneWidget);
        expect(
          Navigator.of(tester.element(find.byType(LoginScreen))).canPop(),
          isFalse,
        );
      },
    );

    testWidgets(
      'Issue B: Exception after Google sign-out tears down A, clears SessionManager/providers, and routes to LoginScreen',
      (tester) async {
        await tester.runAsync(() async {
          final userAId = await seedGoogleUser(
            googleId: 'google_exc_a',
            email: 'exca@gmail.com',
            displayName: 'Exception Alpha',
            noteTitle: 'Exception Alpha Note',
            folderName: 'Alpha Folder',
            taskTitle: 'Exception Alpha Task',
          );
          await sessionManager.saveSession(
            userId: userAId,
            sessionType: SessionType.google,
          );
          await sessionManager.markSessionEstablished();
          await userRepository.hydrateActiveUser(
            userId: userAId,
            sessionType: SessionType.google,
            emailHint: 'exca@gmail.com',
            displayNameHint: 'Exception Alpha',
          );
          await RecentSearchesService.instance.addSearch('exception query');
        });

        final notesProvider = NotesProvider(
          notesRepository: notesRepo,
          foldersRepository: foldersRepo,
        );
        final tasksProvider = TasksProvider(
          engine: TaskEngine(
            repository: tasksRepo,
            scheduler: LoggingReminderScheduler(),
          ),
        );
        addTearDown(() {
          notesProvider.dispose();
          tasksProvider.dispose();
        });

        final authService = _ScriptedAuthService()
          ..enqueue(
            AuthResult.success(
              user: CurrentUser(
                id: 'google_exc_b',
                email: 'excb@gmail.com',
                displayName: 'Beta',
                sessionType: SessionType.google,
                isOffline: false,
                createdAt: DateTime.now(),
              ),
            ),
          );
        final throwingIdentityService = _ThrowingIdentityService(
          StateError('Simulated identity lookup crash'),
        );

        final accountController = AccountController(
          authService: authService,
          userIdentityService: throwingIdentityService,
          sessionManager: sessionManager,
          userRepository: userRepository,
        );

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider(create: (_) => SettingsProvider()),
              ChangeNotifierProvider.value(value: notesProvider),
              ChangeNotifierProvider.value(value: tasksProvider),
            ],
            child: const MaterialApp(
              home: HomeScreen(),
            ),
          ),
        );
        for (int i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 40));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          });
          if (!notesProvider.isLoading && notesProvider.notes.isNotEmpty) {
            break;
          }
        }
        for (int i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        final homeContext = tester.element(find.byType(HomeScreen));
        Navigator.of(homeContext).push(
          MaterialPageRoute<void>(
            builder: (_) => AccountSettingsScreen(controller: accountController),
          ),
        );
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        await tester.tap(find.text('Switch Account'));
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(find.text('Switch account?'), findsOneWidget);

        await tester.tap(find.text('Switch Account').last);
        for (int i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 40));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 30));
          });
          if (!accountController.isBusy &&
              find.byType(LoginScreen).evaluate().isNotEmpty) {
            break;
          }
        }
        for (int i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(throwingIdentityService.callCount, equals(1));
        expect(authService.signOutCount, greaterThanOrEqualTo(1));
        expect(sessionManager.isLoggedIn, isFalse);
        expect(sessionManager.activeUserId, isNull);
        expect(userRepository.currentUser, isNull);
        expect(notesProvider.notes, isEmpty);
        expect(tasksProvider.tasks, isEmpty);
        expect(
          await tester.runAsync(() => RecentSearchesService.instance.load()),
          isEmpty,
        );
        expect(widgetStorage['quicknotes_notes_catalog'], equals('[]'));

        expect(find.byType(LoginScreen), findsOneWidget);
        expect(find.byType(HomeScreen), findsNothing);
        expect(find.byType(AccountSettingsScreen), findsNothing);
        expect(
          find.textContaining('Unexpected error while switching accounts'),
          findsOneWidget,
        );
        expect(
          Navigator.of(tester.element(find.byType(LoginScreen))).canPop(),
          isFalse,
        );
      },
    );

    testWidgets(
      'Issue C: Hydration failure after saveSession(B) fails closed to signed-out LoginScreen root',
      (tester) async {
        late String userBId;
        await tester.runAsync(() async {
          await seedOfflineUserA(
            noteTitle: 'Alpha Hydrate Fail Note',
            taskTitle: 'Alpha Hydrate Fail Task',
          );
          userBId = await seedGoogleUser(
            googleId: 'google_hydrate_fail_b',
            email: 'hydratefailb@gmail.com',
            displayName: 'Beta Hydrate',
            noteTitle: 'Beta Note',
            folderName: 'Beta Folder',
            taskTitle: 'Beta Task',
          );
          await RecentSearchesService.instance.addSearch('hydrate fail query');
        });

        final notesProvider = NotesProvider(
          notesRepository: notesRepo,
          foldersRepository: foldersRepo,
        );
        final tasksProvider = TasksProvider(
          engine: TaskEngine(
            repository: tasksRepo,
            scheduler: LoggingReminderScheduler(),
          ),
        );
        addTearDown(() {
          notesProvider.dispose();
          tasksProvider.dispose();
        });

        final failingUserRepo = _FailingHydrationUserRepository(
          delegate: userRepository,
          sessionManager: sessionManager,
          failForUserId: userBId,
        );

        final authService = _ScriptedAuthService()
          ..enqueue(
            AuthResult.success(
              user: CurrentUser(
                id: 'google_hydrate_fail_b',
                email: 'hydratefailb@gmail.com',
                displayName: 'Beta Hydrate',
                sessionType: SessionType.google,
                isOffline: false,
                createdAt: DateTime.now(),
              ),
            ),
          );

        final accountController = AccountController(
          authService: authService,
          userIdentityService: identityService,
          sessionManager: sessionManager,
          userRepository: failingUserRepo,
        );

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider(create: (_) => SettingsProvider()),
              ChangeNotifierProvider.value(value: notesProvider),
              ChangeNotifierProvider.value(value: tasksProvider),
            ],
            child: const MaterialApp(
              home: HomeScreen(),
            ),
          ),
        );
        for (int i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 40));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          });
          if (!notesProvider.isLoading && notesProvider.notes.isNotEmpty) {
            break;
          }
        }
        for (int i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        final homeContext = tester.element(find.byType(HomeScreen));
        Navigator.of(homeContext).push(
          MaterialPageRoute<void>(
            builder: (_) => AccountSettingsScreen(controller: accountController),
          ),
        );
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        await tester.tap(find.text('Sign in with Google'));
        for (int i = 0; i < 25; i++) {
          await tester.pump(const Duration(milliseconds: 40));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          });
          if (!accountController.isBusy &&
              find.text('Switch account?').evaluate().isNotEmpty) {
            break;
          }
        }
        for (int i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(find.text('Switch account?'), findsOneWidget);

        await tester.tap(find.text('Switch Account'));
        for (int i = 0; i < 250; i++) {
          await tester.pump(const Duration(milliseconds: 10));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          });
          if (!accountController.isBusy &&
              find.byType(LoginScreen).evaluate().isNotEmpty) {
            break;
          }
        }
        for (int i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(accountController.isBusy, isFalse);
        expect(failingUserRepo.failTriggered, isTrue);
        expect(
          failingUserRepo.sessionActiveIdWhenSaveUserFailed,
          equals(userBId),
        );
        expect(authService.signOutCount, greaterThanOrEqualTo(1));
        expect(sessionManager.isLoggedIn, isFalse);
        expect(sessionManager.activeUserId, isNull);
        expect(failingUserRepo.currentUser, isNull);
        expect(notesProvider.notes, isEmpty);
        expect(tasksProvider.tasks, isEmpty);
        expect(
          await tester.runAsync(() => RecentSearchesService.instance.load()),
          isEmpty,
        );
        expect(
          widgetStorage['quicknotes_notes_catalog'],
          anyOf(isNull, equals('[]')),
        );

        expect(find.byType(LoginScreen), findsOneWidget);
        expect(find.byType(HomeScreen), findsNothing);
        expect(find.byType(AccountSettingsScreen), findsNothing);
        expect(find.textContaining('Failed to switch account'), findsOneWidget);
        expect(
          Navigator.of(tester.element(find.byType(LoginScreen))).canPop(),
          isFalse,
        );
      },
    );
  });
}
