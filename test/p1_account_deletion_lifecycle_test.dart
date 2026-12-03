import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';
import 'package:workmanager/workmanager.dart';

import 'package:quick_notes/controllers/account_controller.dart';
import 'package:quick_notes/controllers/login_controller.dart';
import 'package:quick_notes/models/auto_backup_config.dart';
import 'package:quick_notes/models/auto_backup_frequency.dart';
import 'package:quick_notes/models/current_user.dart';
import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/identity_link_result.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/reminder_mode.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/user.dart';
import 'package:quick_notes/models/user_identity.dart';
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
import 'package:quick_notes/services/backup/auto_backup_scheduler.dart';
import 'package:quick_notes/services/backup/backup_integrity.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/backup_storage_adapter.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/local_profile_service.dart';
import 'package:quick_notes/services/recent_searches_service.dart';
import 'package:quick_notes/services/recovery/first_run_recovery_detector.dart';
import 'package:quick_notes/services/recovery/recovery_completion_store.dart';
import 'package:quick_notes/services/reminder_scheduler.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/task_engine.dart';
import 'package:quick_notes/services/user_identity_service.dart';
import 'package:quick_notes/services/widget_data_adapter.dart';
import 'package:quick_notes/views/screens/account/account_settings_screen.dart';
import 'package:quick_notes/views/screens/account/delete_account_screen.dart';
import 'package:quick_notes/views/screens/home_screen.dart';
import 'package:quick_notes/views/screens/login_screen.dart';

class _ScriptedAuthService implements AuthenticationService {
  final List<AuthResult> _queue = [];
  int signInCount = 0;
  int signOutCount = 0;
  bool throwOnSignOut = false;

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
    if (throwOnSignOut) {
      throw StateError('Simulated Google signOut error');
    }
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

class _SpyBackgroundWorkScheduler implements BackgroundWorkScheduler {
  final List<String> registeredUniqueNames = [];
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

class _FailingPurgeIdentityRepository implements UserIdentityRepository {
  final UserIdentityRepository _delegate;

  _FailingPurgeIdentityRepository(this._delegate);

  @override
  Future<UserIdentity?> findIdentity(String provider, String providerUserId) =>
      _delegate.findIdentity(provider, providerUserId);

  @override
  Future<UserIdentity?> findIdentityForUser(String userId, String provider) =>
      _delegate.findIdentityForUser(userId, provider);

  @override
  Future<User?> findUserById(String id) => _delegate.findUserById(id);

  @override
  Future<void> updateLastAuthenticatedAt(String identityId, DateTime timestamp) =>
      _delegate.updateLastAuthenticatedAt(identityId, timestamp);

  @override
  Future<String> createCanonicalUserWithIdentity({
    required String provider,
    required String providerUserId,
    String? email,
    String? displayName,
    String? photoUrl,
  }) =>
      _delegate.createCanonicalUserWithIdentity(
        provider: provider,
        providerUserId: providerUserId,
        email: email,
        displayName: displayName,
        photoUrl: photoUrl,
      );

  @override
  Future<IdentityLinkResult> linkIdentityToActiveUser({
    required String activeUserId,
    required String provider,
    required String providerUserId,
    String? email,
    String? displayName,
    String? photoUrl,
  }) =>
      _delegate.linkIdentityToActiveUser(
        activeUserId: activeUserId,
        provider: provider,
        providerUserId: providerUserId,
        email: email,
        displayName: displayName,
        photoUrl: photoUrl,
      );

  @override
  Future<PurgedAccountSnapshot> purgeUserAccountData(String userId) async {
    throw StateError('Simulated SQLite account purge failure');
  }
}

class _FakeBackupStorageAdapter implements BackupStorageAdapter {
  List<RemoteBackupMetadata> backups;

  _FakeBackupStorageAdapter(this.backups);

  @override
  Future<List<RemoteBackupMetadata>> listBackups() async => backups;

  @override
  Future<File> downloadBackup({
    required String remoteFileId,
    required File destinationLocalFile,
  }) =>
      throw UnimplementedError();

  @override
  Future<RemoteBackupMetadata> uploadBackup({
    required File localBackupFile,
    required BackupManifest manifest,
  }) =>
      throw UnimplementedError();

  @override
  Future<void> deleteBackup(String remoteFileId) => throw UnimplementedError();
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

  Future<String> seedOfflineUser({
    String displayName = 'Offline Alpha',
    String noteTitle = 'Offline Note',
    String folderName = 'Offline Folder',
    String taskTitle = 'Offline Task',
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
      content: 'Offline content',
      tags: const ['offlineTag'],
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

  Future<String> seedRichGoogleUser({
    required String googleId,
    required String email,
    required String displayName,
    required String prefix,
    List<Map<String, dynamic>> extraAttachments = const [],
    String extraMarkdown = '',
    bool includeArchivedLockedTrashed = true,
  }) async {
    final userId = await identityService.getOrCreateCanonicalUser(
      provider: 'google',
      providerUserId: googleId,
      email: email,
      displayName: displayName,
    );

    await sessionManager.saveSession(
      userId: userId,
      sessionType: SessionType.google,
    );
    await sessionManager.markSessionEstablished();
    await userRepository.hydrateActiveUser(
      userId: userId,
      sessionType: SessionType.google,
      emailHint: email,
      displayNameHint: displayName,
    );

    final now = DateTime.now();
    final activeFolder = Folder(
      id: const Uuid().v4(),
      userId: userId,
      name: '$prefix Active Folder',
      createdAt: now,
      updatedAt: now,
    );
    await foldersRepo.insertFolder(activeFolder);

    if (includeArchivedLockedTrashed) {
      final trashedFolder = Folder(
        id: const Uuid().v4(),
        userId: userId,
        name: '$prefix Trashed Folder',
        isDeleted: true,
        deletedAt: now,
        createdAt: now,
        updatedAt: now,
      );
      await foldersRepo.insertFolder(trashedFolder);
      final db = await DatabaseService.instance.database;
      await db.update(
        'folders',
        {'isDeleted': 1, 'deletedAt': now.toIso8601String()},
        where: 'id = ?',
        whereArgs: [trashedFolder.id],
      );
    }

    await notesRepo.insertNote(Note(
      id: const Uuid().v4(),
      userId: userId,
      title: '$prefix Active Note',
      content: 'Active body $extraMarkdown',
      category: 'Work',
      tags: const ['tag1'],
      attachments: extraAttachments,
      colorValue: 0xFFFFFFFF,
      folderId: activeFolder.id,
      isPinned: true,
      createdAt: now,
      updatedAt: now,
    ));

    if (includeArchivedLockedTrashed) {
      await notesRepo.insertNote(Note(
        id: const Uuid().v4(),
        userId: userId,
        title: '$prefix Archived Note',
        content: 'Archived content',
        category: 'Personal',
        tags: const [],
        attachments: const [],
        colorValue: 0xFFFFFFFF,
        isArchived: true,
        createdAt: now,
        updatedAt: now,
      ));

      await notesRepo.insertNote(Note(
        id: const Uuid().v4(),
        userId: userId,
        title: '$prefix Locked Note',
        content: 'Secret vault note',
        tags: const [],
        attachments: const [],
        colorValue: 0xFFFFFFFF,
        isLocked: true,
        createdAt: now,
        updatedAt: now,
      ));

      final trashedNoteId = const Uuid().v4();
      await notesRepo.insertNote(Note(
        id: trashedNoteId,
        userId: userId,
        title: '$prefix Trashed Note',
        content: 'Trashed content',
        tags: const [],
        attachments: const [],
        colorValue: 0xFFFFFFFF,
        createdAt: now,
        updatedAt: now,
      ));
      await notesRepo.trashNote(trashedNoteId);
    }

    await tasksRepo.insertTask(TaskItem(
      id: const Uuid().v4(),
      userId: userId,
      title: '$prefix Active Task',
      dueDate: now.add(const Duration(hours: 2)),
      priority: 'High',
      reminderTime: now.add(const Duration(hours: 1)),
      reminderEnabled: true,
      reminderMode: ReminderMode.alarm,
      createdAt: now,
      updatedAt: now,
    ));

    if (includeArchivedLockedTrashed) {
      final trashedTaskId = const Uuid().v4();
      await tasksRepo.insertTask(TaskItem(
        id: trashedTaskId,
        userId: userId,
        title: '$prefix Trashed Task',
        dueDate: now.add(const Duration(hours: 3)),
        priority: 'Low',
        createdAt: now,
        updatedAt: now,
      ));
      await tasksRepo.trashTask(trashedTaskId);
    }

    return userId;
  }

  Future<int> countRows(String table, String where, List<Object?> args) async {
    final db = await DatabaseService.instance.database;
    final res = await db.rawQuery(
      'SELECT COUNT(*) as cnt FROM $table WHERE $where',
      args,
    );
    return (res.first['cnt'] as num?)?.toInt() ?? 0;
  }

  group('P1 Account Deletion Lifecycle Hardening Suite', () {
    testWidgets(
      'Test 1: Cancelling Delete Account confirmation performs zero mutation',
      (tester) async {
        late String userAId;
        await tester.runAsync(() async {
          userAId = await seedRichGoogleUser(
            googleId: 'google_cancel_a',
            email: 'cancela@gmail.com',
            displayName: 'Cancel Alpha',
            prefix: 'Cancel',
            includeArchivedLockedTrashed: false,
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

        final authService = _ScriptedAuthService();
        final accountController = AccountController(
          authService: authService,
          userRepository: userRepository,
          sessionManager: sessionManager,
          identityRepository: identityRepo,
        );

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider(create: (_) => SettingsProvider()),
              ChangeNotifierProvider.value(value: notesProvider),
              ChangeNotifierProvider.value(value: tasksProvider),
            ],
            child: MaterialApp(
              home: DeleteAccountScreen(controller: accountController),
            ),
          ),
        );
        for (int i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 30));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          });
          if (!notesProvider.isLoading && notesProvider.notes.isNotEmpty) {
            break;
          }
        }
        for (int i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }

        expect(find.text('Delete Account'), findsOneWidget);
        expect(find.textContaining('Google Drive backups are not deleted'),
            findsOneWidget);
        expect(find.textContaining('send an email'), findsNothing);

        await tester.tap(find.text('Delete Account'));
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(find.text('Delete account?'), findsOneWidget);

        await tester.tap(find.text('Cancel'));
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }

        expect(find.text('Delete account?'), findsNothing);
        expect(find.byType(DeleteAccountScreen), findsOneWidget);
        expect(sessionManager.activeUserId, equals(userAId));
        expect(sessionManager.isLoggedIn, isTrue);
        expect(authService.signOutCount, equals(0));
        expect(userRepository.currentUser?.id, equals(userAId));
        expect(notesProvider.notes, isNotEmpty);
        expect(tasksProvider.tasks, isNotEmpty);
        final usersCnt = await tester.runAsync(
          () => countRows('users', 'id = ?', [userAId]),
        );
        final notesCnt = await tester.runAsync(
          () => countRows('notes', 'userId = ?', [userAId]),
        );
        expect(usersCnt, equals(1));
        expect(notesCnt, equals(1));
      },
    );

    test(
      'Tests 2, 4-19: Google account deletion clears session, all SQLite user rows, prefs, recovery, providers, vault, widget, searches, and cancels backup',
      () async {
        const googleId = 'google_full_delete_uid';
        final userAId = await seedRichGoogleUser(
          googleId: googleId,
          email: 'full_delete@gmail.com',
          displayName: 'Full Delete User',
          prefix: 'DelA',
          includeArchivedLockedTrashed: true,
        );
        final providerHash = BackupIntegrity.sha256String(googleId);

        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('sync_cursor_$userAId', 'cursor_a_999');

        final autoBackupRepo = AutoBackupSettingsRepository();
        await autoBackupRepo.saveConfig(AutoBackupConfig(
          userId: userAId,
          frequency: AutoBackupFrequency.daily,
          enabledAt: DateTime.now().subtract(const Duration(days: 1)),
        ));
        await autoBackupRepo.recordAutomatedCloudBackupId(userAId, 'drive_file_1');

        final recoveryStore = RecoveryCompletionStore();
        await recoveryStore.setStatus(
          providerHash,
          RecoveryCompletionStatus.restored,
        );

        await RecentSearchesService.instance.addSearch('deleted user secret query');

        final schedulerSpy = _SpyBackgroundWorkScheduler();
        final autoBackupScheduler = AutoBackupScheduler(
          scheduler: schedulerSpy,
          isAndroid: true,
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

        // Filter feed strictly to 'Ideas' (note is in 'Work') + unlock Vault
        // so Test 7 & Test 16 prove filter-hidden, archived, locked, trashed notes
        // are all deleted and vault lock resets TRUE -> FALSE.
        notesProvider.setSelectedCategory('Ideas');
        expect(notesProvider.notes, isEmpty);
        final unlocked = await notesProvider.unlockVault('1234');
        expect(unlocked, isTrue);
        expect(notesProvider.isVaultUnlocked, isTrue);

        final authService = _ScriptedAuthService();
        // Also ensure authService signOut exception does not preserve account
        authService.throwOnSignOut = true;

        final controller = AccountController(
          authService: authService,
          userIdentityService: identityService,
          identityRepository: identityRepo,
          sessionManager: sessionManager,
          userRepository: userRepository,
          recoveryCompletionStore: recoveryStore,
          autoBackupScheduler: autoBackupScheduler,
          autoBackupSettingsRepository: autoBackupRepo,
        );

        final result = await controller.deleteCurrentAccount(
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );

        expect(result.action, equals(AccountDeleteAction.deleted));
        expect(result.requiresLoginRoot, isTrue);
        expect(authService.signOutCount, equals(1));

        // Test 2: SessionManager cleared
        expect(sessionManager.activeUserId, isNull);
        expect(sessionManager.isLoggedIn, isFalse);
        expect(sessionManager.hasEstablishedSession, isFalse);
        expect(await sessionManager.getAccessToken(), isNull);
        expect(await sessionManager.getIdToken(), isNull);

        // UserRepository & flat profile keys cleared
        expect(userRepository.currentUser, isNull);
        expect(prefs.getString('user_profile_$userAId'), isNull);
        expect(prefs.getString('profile_username'), isNull);
        expect(prefs.getString('profile_email'), isNull);

        // Tests 4-10: SQLite tables completely purged for userAId
        expect(await countRows('users', 'id = ?', [userAId]), equals(0));
        expect(await countRows('user_identities', 'userId = ?', [userAId]),
            equals(0));
        expect(
            await countRows('user_profiles', 'userId = ?', [userAId]), equals(0));
        expect(await countRows('notes', 'userId = ?', [userAId]), equals(0));
        expect(await countRows('folders', 'userId = ?', [userAId]), equals(0));
        expect(await countRows('tasks', 'userId = ?', [userAId]), equals(0));
        expect(
            await countRows('sync_outbox', 'userId = ?', [userAId]), equals(0));

        // Tests 11-13: Sync cursor, AutoBackupSettings, AutoBackupScheduler cancelled
        expect(prefs.getString('sync_cursor_$userAId'), isNull);
        expect(await autoBackupRepo.hasUserConfig(userAId), isFalse);
        expect(await autoBackupRepo.getAutomatedCloudBackupIds(userAId), isEmpty);
        expect(
          schedulerSpy.cancelledUniqueNames,
          contains(AutoBackupScheduler.uniqueTaskNameForUser(userAId)),
        );

        // Tests 14-18: Providers, vault lock, widget snapshot, recent searches cleared
        expect(notesProvider.notes, isEmpty);
        expect(notesProvider.allActiveNotes, isEmpty);
        expect(notesProvider.trashNotes, isEmpty);
        expect(notesProvider.folders, isEmpty);
        expect(notesProvider.isVaultUnlocked, isFalse);
        expect(tasksProvider.tasks, isEmpty);
        expect(widgetStorage['quicknotes_notes_catalog'], equals('[]'));
        expect(await RecentSearchesService.instance.load(), isEmpty);

        // Test 19: Recovery status cleared
        expect(
          await recoveryStore.getStatus(providerHash),
          equals(RecoveryCompletionStatus.notCompleted),
        );

        notesProvider.dispose();
        tasksProvider.dispose();
      },
    );

    test(
      'Test 3 & Section 20: Offline user deletion clears session/data and allows fresh offline account creation without leakage',
      () async {
        final offlineAId = await seedOfflineUser(
          displayName: 'Offline A',
          noteTitle: 'Offline Secret A',
          folderName: 'Offline Folder A',
          taskTitle: 'Offline Task A',
        );
        await RecentSearchesService.instance.addSearch('offline secret search');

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

        final controller = AccountController(
          authService: _ScriptedAuthService(),
          identityRepository: identityRepo,
          sessionManager: sessionManager,
          userRepository: userRepository,
        );

        final res = await controller.deleteCurrentAccount(
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );

        expect(res.action, equals(AccountDeleteAction.deleted));
        expect(sessionManager.activeUserId, isNull);
        expect(sessionManager.isLoggedIn, isFalse);
        expect(userRepository.currentUser, isNull);
        expect(notesProvider.notes, isEmpty);
        expect(tasksProvider.tasks, isEmpty);
        expect(await RecentSearchesService.instance.load(), isEmpty);
        expect(widgetStorage['quicknotes_notes_catalog'], equals('[]'));
        expect(await countRows('users', 'id = ?', [offlineAId]), equals(0));
        expect(await countRows('user_profiles', 'userId = ?', [offlineAId]),
            equals(0));
        expect(await countRows('notes', 'userId = ?', [offlineAId]), equals(0));

        // Create new offline account
        final loginController = LoginController(
          sessionManager: sessionManager,
          userRepository: userRepository,
          userIdentityService: identityService,
        );
        final loginOutcome = await loginController.handleOfflineSignIn();
        expect(loginOutcome, equals(LoginResult.navigateToProfile));

        final newOfflineId = sessionManager.activeUserId;
        expect(newOfflineId, isNotNull);
        expect(newOfflineId, startsWith('usr_local_'));
        expect(newOfflineId, isNot(equals(offlineAId)));

        await notesProvider.loadFolders();
        await notesProvider.loadNotes();
        await tasksProvider.loadTasks();
        expect(notesProvider.notes, isEmpty);
        expect(notesProvider.folders, isEmpty);
        expect(tasksProvider.tasks, isEmpty);

        notesProvider.dispose();
        tasksProvider.dispose();
      },
    );

    testWidgets(
      'Tests 20 & 21: DeleteAccountScreen replaces navigation root with LoginScreen and makes Home/Settings unreachable via Back',
      (tester) async {
        await tester.runAsync(() async {
          await seedRichGoogleUser(
            googleId: 'google_nav_del',
            email: 'navdel@gmail.com',
            displayName: 'Alpha Delete UI',
            prefix: 'AlphaNav',
            includeArchivedLockedTrashed: false,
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

        final authService = _ScriptedAuthService();
        final accountController = AccountController(
          authService: authService,
          identityRepository: identityRepo,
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
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }

        expect(find.byType(HomeScreen), findsOneWidget);
        expect(find.textContaining('AlphaNav', skipOffstage: false),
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

        await tester.tap(find.text('Delete your data and account'));
        for (int i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.byType(DeleteAccountScreen), findsOneWidget);

        await tester.tap(find.text('Delete Account'));
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(find.text('Delete account?'), findsOneWidget);

        await tester.tap(find.text('Delete Account').last);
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
        expect(sessionManager.isLoggedIn, isFalse);
        expect(sessionManager.activeUserId, isNull);
        expect(find.byType(LoginScreen), findsOneWidget);
        expect(find.byType(HomeScreen), findsNothing);
        expect(find.byType(AccountSettingsScreen), findsNothing);
        expect(find.byType(DeleteAccountScreen), findsNothing);
        expect(find.textContaining('AlphaNav', skipOffstage: false), findsNothing);
        expect(find.text('Your Quick Notes account has been deleted.'),
            findsOneWidget);
        expect(
          Navigator.of(tester.element(find.byType(LoginScreen))).canPop(),
          isFalse,
        );
      },
    );

    test(
      'Tests 22 & 23: Multi-user isolation preserves User B SQLite rows, settings, and shared attachment files',
      () async {
        final tempDocsDir = await Directory.systemTemp.createTemp('qn_del_att_');
        addTearDown(() async {
          if (await tempDocsDir.exists()) {
            await tempDocsDir.delete(recursive: true);
          }
        });

        final imagesDir = Directory(p.join(tempDocsDir.path, 'images'));
        await imagesDir.create(recursive: true);
        final fileAOnly = File(p.join(imagesDir.path, 'only_a.jpg'))
          ..writeAsBytesSync([1, 2, 3]);
        final fileShared = File(p.join(imagesDir.path, 'shared_ab.jpg'))
          ..writeAsBytesSync([4, 5, 6]);
        final fileBOnly = File(p.join(imagesDir.path, 'only_b.jpg'))
          ..writeAsBytesSync([7, 8, 9]);

        // Seed User B first (including shared_ab.jpg & only_b.jpg)
        final userBId = await seedRichGoogleUser(
          googleId: 'google_iso_b',
          email: 'isob@gmail.com',
          displayName: 'Beta Preserved',
          prefix: 'BetaIso',
          extraAttachments: [
            {'path': fileShared.path, 'type': 'image'},
            {'path': 'attachment://only_b.jpg', 'type': 'image'},
          ],
          extraMarkdown: '![bimg](attachment://only_b.jpg)',
          includeArchivedLockedTrashed: true,
        );
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('sync_cursor_$userBId', 'cursor_b_safe');
        final backupRepo = AutoBackupSettingsRepository();
        await backupRepo.saveConfig(AutoBackupConfig(
          userId: userBId,
          frequency: AutoBackupFrequency.weekly,
          enabledAt: DateTime.now(),
        ));
        final recoveryStore = RecoveryCompletionStore();
        final hashB = BackupIntegrity.sha256String('google_iso_b');
        await recoveryStore.setStatus(hashB, RecoveryCompletionStatus.restored);

        // Seed User A (including only_a.jpg & shared_ab.jpg)
        final userAId = await seedRichGoogleUser(
          googleId: 'google_iso_a',
          email: 'isoa@gmail.com',
          displayName: 'Alpha Deleted',
          prefix: 'AlphaIso',
          extraAttachments: [
            {'path': fileAOnly.path, 'type': 'image'},
            {'path': 'attachment://shared_ab.jpg', 'type': 'image'},
          ],
          extraMarkdown: '![aimg](attachment://only_a.jpg)',
          includeArchivedLockedTrashed: true,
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

        final controller = AccountController(
          authService: _ScriptedAuthService(),
          identityRepository: identityRepo,
          sessionManager: sessionManager,
          userRepository: userRepository,
          recoveryCompletionStore: recoveryStore,
          autoBackupSettingsRepository: backupRepo,
          customDocumentsDir: tempDocsDir,
        );

        final res = await controller.deleteCurrentAccount(
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );
        expect(res.action, equals(AccountDeleteAction.deleted));

        // User A files & DB purged; shared & B-only files protected
        expect(fileAOnly.existsSync(), isFalse);
        expect(fileShared.existsSync(), isTrue);
        expect(fileBOnly.existsSync(), isTrue);

        expect(await countRows('users', 'id = ?', [userAId]), equals(0));
        expect(await countRows('users', 'id = ?', [userBId]), equals(1));
        expect(await countRows('user_identities', 'userId = ?', [userBId]),
            equals(1));
        expect(await countRows('user_profiles', 'userId = ?', [userBId]),
            equals(1));
        expect(
            await countRows('notes', 'userId = ?', [userBId]), equals(4));
        expect(
            await countRows('folders', 'userId = ?', [userBId]), equals(2));
        expect(
            await countRows('tasks', 'userId = ?', [userBId]), equals(2));
        expect(await countRows('sync_outbox', 'userId = ?', [userBId]),
            greaterThan(0));
        expect(prefs.getString('sync_cursor_$userBId'), equals('cursor_b_safe'));
        expect(await backupRepo.hasUserConfig(userBId), isTrue);
        expect(
          await recoveryStore.getStatus(hashB),
          equals(RecoveryCompletionStatus.restored),
        );

        notesProvider.dispose();
        tasksProvider.dispose();
      },
    );

    test(
      'Test 24 & Section 19: Re-signing in with same Google account creates fresh canonical user and does not resurrect deleted data',
      () async {
        const googleId = 'google_resign_uid';
        const googleEmail = 'resign@gmail.com';
        final oldUserId = await seedRichGoogleUser(
          googleId: googleId,
          email: googleEmail,
          displayName: 'Original User',
          prefix: 'OldResign',
          includeArchivedLockedTrashed: true,
        );

        final recoveryStore = RecoveryCompletionStore();
        await recoveryStore.setStatus(
          BackupIntegrity.sha256String(googleId),
          RecoveryCompletionStatus.restored,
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

        final accountController = AccountController(
          authService: _ScriptedAuthService(),
          identityRepository: identityRepo,
          sessionManager: sessionManager,
          userRepository: userRepository,
          recoveryCompletionStore: recoveryStore,
        );

        final delRes = await accountController.deleteCurrentAccount(
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );
        expect(delRes.action, equals(AccountDeleteAction.deleted));

        // Drive backup preserved remotely; re-signing in discovers Drive backup
        // for a brand-new canonical user without resurrecting oldUserId.
        final authService = _ScriptedAuthService()
          ..enqueue(AuthResult.success(
            user: CurrentUser(
              id: googleId,
              email: googleEmail,
              displayName: 'Fresh Return User',
              sessionType: SessionType.google,
              isOffline: false,
              createdAt: DateTime.now(),
            ),
          ));

        final detector = FirstRunRecoveryDetector(
          storageAdapter: _FakeBackupStorageAdapter([
            RemoteBackupMetadata(
              remoteFileId: 'drive_backup_1',
              fileName: 'quicknotes_backup.qnb',
              fileSizeBytes: 4096,
              createdAt: DateTime.now().subtract(const Duration(hours: 2)),
              backupId: 'backup_uuid_1',
              formatVersion: 1,
              databaseSchemaVersion: 18,
              appVersion: '1.0.0',
              noteCount: 3,
              folderCount: 1,
              taskCount: 2,
              attachmentCount: 0,
              providerUserIdHash: BackupIntegrity.sha256String(googleId),
              sha256Checksum: 'deadbeef',
            ),
          ]),
          completionStore: recoveryStore,
          sessionManager: sessionManager,
        );

        final loginController = LoginController(
          authService: authService,
          userIdentityService: identityService,
          sessionManager: sessionManager,
          userRepository: userRepository,
          recoveryDetector: detector,
        );

        final loginRes = await loginController.handleGoogleSignIn();
        expect(loginRes, equals(LoginResult.navigateToRecovery));

        final newUserId = sessionManager.activeUserId;
        expect(newUserId, isNotNull);
        expect(newUserId, isNot(equals(oldUserId)));
        expect(await countRows('users', 'id = ?', [oldUserId]), equals(0));
        expect(await countRows('users', 'id = ?', [newUserId]), equals(1));
        expect(await countRows('user_identities', 'userId = ?', [newUserId]),
            equals(1));
        expect(await countRows('user_profiles', 'userId = ?', [newUserId]),
            equals(1));
        expect(await countRows('notes', 'userId = ?', [newUserId]), equals(0));
        expect(await countRows('tasks', 'userId = ?', [newUserId]), equals(0));
        expect(await countRows('sync_outbox', 'userId = ?', [newUserId]),
            equals(0));

        notesProvider.dispose();
        tasksProvider.dispose();
      },
    );

    testWidgets(
      'Test 25: Unexpected exception during account deletion fails closed to LoginScreen root and clears session/providers',
      (tester) async {
        await tester.runAsync(() async {
          await seedRichGoogleUser(
            googleId: 'google_fail_del',
            email: 'faildel@gmail.com',
            displayName: 'Fail Alpha',
            prefix: 'FailDel',
            includeArchivedLockedTrashed: false,
          );
          await RecentSearchesService.instance.addSearch('fail query');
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

        final authService = _ScriptedAuthService();
        final accountController = AccountController(
          authService: authService,
          identityRepository: _FailingPurgeIdentityRepository(identityRepo),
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
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }

        final homeContext = tester.element(find.byType(HomeScreen));
        Navigator.of(homeContext).push(
          MaterialPageRoute<void>(
            builder: (_) => DeleteAccountScreen(controller: accountController),
          ),
        );
        for (int i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        await tester.tap(find.text('Delete Account'));
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }
        await tester.tap(find.text('Delete Account').last);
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

        expect(find.byType(LoginScreen), findsOneWidget);
        expect(find.byType(HomeScreen), findsNothing);
        expect(find.byType(DeleteAccountScreen), findsNothing);
        expect(find.textContaining('Failed to delete account'), findsOneWidget);
        expect(
          Navigator.of(tester.element(find.byType(LoginScreen))).canPop(),
          isFalse,
        );
      },
    );

    test(
      'Test 26: Deletion is blocked while BackupOperationLock is active without mutating state',
      () async {
        final userAId = await seedRichGoogleUser(
          googleId: 'google_locked_del',
          email: 'lockeddel@gmail.com',
          displayName: 'Locked Alpha',
          prefix: 'LockedDel',
          includeArchivedLockedTrashed: false,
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

        final tempLockDir = await Directory.systemTemp.createTemp('qn_lock_');
        final lockFile = File(p.join(tempLockDir.path, 'test.lock'));
        final backupLock = BackupOperationLock();
        final acquired = await backupLock.acquire(
          operation: 'manual_backup',
          userId: userAId,
          lockFile: lockFile,
        );
        expect(acquired, isTrue);

        addTearDown(() async {
          await backupLock.release();
          if (await tempLockDir.exists()) {
            await tempLockDir.delete(recursive: true);
          }
          notesProvider.dispose();
          tasksProvider.dispose();
        });

        final controller = AccountController(
          authService: _ScriptedAuthService(),
          identityRepository: identityRepo,
          sessionManager: sessionManager,
          userRepository: userRepository,
          backupLock: backupLock,
        );

        final res = await controller.deleteCurrentAccount(
          notesProvider: notesProvider,
          tasksProvider: tasksProvider,
        );

        expect(res.action, equals(AccountDeleteAction.blocked));
        expect(res.requiresLoginRoot, isFalse);
        expect(sessionManager.activeUserId, equals(userAId));
        expect(sessionManager.isLoggedIn, isTrue);
        expect(userRepository.currentUser?.id, equals(userAId));
        expect(notesProvider.notes, isNotEmpty);
        expect(tasksProvider.tasks, isNotEmpty);
        expect(await countRows('users', 'id = ?', [userAId]), equals(1));
        expect(await countRows('notes', 'userId = ?', [userAId]), equals(1));
      },
    );
  });
}
