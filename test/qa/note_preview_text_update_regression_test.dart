import 'dart:async';
import 'dart:io';

import 'package:audioplayers_platform_interface/audioplayers_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/premium/premium.dart';
import 'package:quick_notes/providers/notes_provider.dart';
import 'package:quick_notes/providers/settings_provider.dart';
import 'package:quick_notes/providers/tasks_provider.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/vault_service.dart';
import 'package:quick_notes/services/widget_data_adapter.dart';
import 'package:quick_notes/views/screens/note_editor_screen.dart';
import 'package:quick_notes/views/screens/search_screen.dart';
import 'package:quick_notes/views/widgets/new_single_document_editor.dart';
import 'package:quick_notes/views/widgets/note_card.dart';
import 'package:quick_notes/views/widgets/notes_stack_widget.dart';
import 'package:quick_notes/views/widgets/quick_notes_liquid_glass_back_button.dart';
import 'package:quick_notes/views/widgets/search_note_card.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:timezone/data/latest_all.dart' as tz;

class _StubAudioplayersPlatform extends AudioplayersPlatformInterface {
  final Map<String, StreamController<AudioEvent>> _controllers = {};

  @override
  Future<void> create(String playerId) async {}
  @override
  Future<void> dispose(String playerId) async {
    await _controllers[playerId]?.close();
    _controllers.remove(playerId);
  }
  @override
  Future<void> emitLog(String playerId, String message) async {}
  @override
  Future<void> emitError(String playerId, String code, String message) async {}
  @override
  Future<int?> getCurrentPosition(String playerId) async => 0;
  @override
  Future<int?> getDuration(String playerId) async => 0;
  @override
  Future<void> pause(String playerId) async {}
  @override
  Future<void> release(String playerId) async {}
  @override
  Future<void> resume(String playerId) async {}
  @override
  Future<void> seek(String playerId, Duration position) async {}
  @override
  Future<void> setAudioContext(String playerId, AudioContext ctx) async {}
  @override
  Future<void> setBalance(String playerId, double balance) async {}
  @override
  Future<void> setPlaybackRate(String playerId, double playbackRate) async {}
  @override
  Future<void> setPlayerMode(String playerId, PlayerMode mode) async {}
  @override
  Future<void> setReleaseMode(String playerId, ReleaseMode mode) async {}
  @override
  Future<void> setSourceBytes(String playerId, Uint8List bytes,
      {String? mimeType}) async {}
  @override
  Future<void> setSourceUrl(String playerId, String url,
      {bool? isLocal, String? mimeType}) async {}
  @override
  Future<void> setVolume(String playerId, double volume) async {}
  @override
  Future<void> stop(String playerId) async {}
  @override
  Stream<AudioEvent> getEventStream(String playerId) => _controllers
      .putIfAbsent(playerId, () => StreamController<AudioEvent>.broadcast())
      .stream;
}

class _StubGlobalAudioplayersPlatform
    extends GlobalAudioplayersPlatformInterface {
  final StreamController<GlobalAudioEvent> _controller =
      StreamController<GlobalAudioEvent>.broadcast();
  @override
  Future<void> init() async {}
  @override
  Future<void> setGlobalAudioContext(AudioContext ctx) async {}
  @override
  Future<void> emitGlobalLog(String message) async {}
  @override
  Future<void> emitGlobalError(String code, String message) async {}
  @override
  Stream<GlobalAudioEvent> getGlobalEventStream() => _controller.stream;
}

class _EmptyTasksRepository implements TasksRepository {
  @override
  Future<List<TaskItem>> getTasks() async => const [];
  @override
  Future<List<TaskItem>> getTrashTasks() async => const [];
  @override
  Future<List<TaskItem>> getTasksForDate(DateTime date) async => const [];
  @override
  Future<int> insertTask(TaskItem task) async => 1;
  @override
  Future<int> updateTask(TaskItem task) async => 1;
  @override
  Future<int> trashTask(String id) async => 1;
  @override
  Future<int> restoreTask(String id) async => 1;
  @override
  Future<int> deleteTask(String id) async => 1;
  @override
  Future<int> emptyTrash() async => 1;
  @override
  Future<int> generateUniqueNotificationId() async => 1;
}

class _StubTasksProvider extends TasksProvider {
  _StubTasksProvider() : super(tasksRepository: _EmptyTasksRepository());

  @override
  List<TaskItem> get tasks => const [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  final Map<String, String> secureStore = {};

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    tz.initializeTimeZones();

    tempDir = Directory.systemTemp.createTempSync('qn_preview_reg_');

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async => tempDir.path,
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall call) async {
        final args = (call.arguments as Map?)?.cast<Object?, Object?>() ?? {};
        final key = args['key'] as String?;
        switch (call.method) {
          case 'read':
            return key != null ? secureStore[key] : null;
          case 'write':
            final val = args['value'] as String?;
            if (key != null && val != null) {
              secureStore[key] = val;
            }
            return null;
          case 'delete':
            if (key != null) secureStore.remove(key);
            return null;
          case 'deleteAll':
            secureStore.clear();
            return null;
          case 'readAll':
            return Map<String, String>.from(secureStore);
          default:
            return null;
        }
      },
    );

    for (final ch in const [
      'home_widget',
      'class.yiss.home_widget',
      'es.antonborri.home_widget',
      'dexterous.com/flutter/local_notifications',
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        MethodChannel(ch),
        (MethodCall call) async => true,
      );
    }

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/permissions/methods'),
      (MethodCall call) async => 1,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.record/messages'),
      (MethodCall call) async => null,
    );

    AudioplayersPlatformInterface.instance = _StubAudioplayersPlatform();
    GlobalAudioplayersPlatformInterface.instance =
        _StubGlobalAudioplayersPlatform();
  });

  tearDownAll(() {
    try {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<NotesProvider> createFreshSessionAndProvider(String userId) async {
    SharedPreferences.setMockInitialValues({
      'has_completed_onboarding': true,
      'session_type': 'offline',
      'active_user_id': userId,
    });
    final sessionManager = SessionManager();
    await sessionManager.init();
    await sessionManager.saveSession(
      userId: userId,
      sessionType: SessionType.offline,
    );
    final provider = NotesProvider(
      notesRepository: SqliteNotesRepository(),
      foldersRepository: SqliteFoldersRepository(),
    );
    WidgetDataAdapter.instance.resetForTesting();
    await provider.loadNotes();
    return provider;
  }

  group('Gate 2 P1 — previewText refresh & Search discovery regression', () {
    testWidgets(
      'Editing existing note refreshes persisted previewText, enables Search discovery, and updates Home/NoteCard/SearchNoteCard previews',
      (WidgetTester tester) async {
        late NotesProvider notesProvider;
        late Note initialNote;
        late SettingsProvider settingsProvider;
        late _StubTasksProvider tasksProvider;
        late PremiumEntitlementManager entitlement;

        await tester.runAsync(() async {
          notesProvider =
              await createFreshSessionAndProvider('usr_preview_reg_1');
          await notesProvider.addNote(
            title: 'Editable Preview Note',
            content: '- [ ] OriginalChecklist\nInitialParagraph',
            colorIndex: 0,
            tags: const [],
            attachments: const [],
          );
          initialNote = notesProvider.notes.first;
          settingsProvider = SettingsProvider();
          tasksProvider = _StubTasksProvider();
          entitlement = PremiumEntitlementManager();
        });

        expect(notesProvider.notes.length, equals(1));
        expect(
          initialNote.previewText,
          equals('☐ OriginalChecklist\nInitialParagraph'),
        );

        // Open existing note in NoteEditorScreen and edit body text.
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<NotesProvider>.value(value: notesProvider),
              ChangeNotifierProvider<SettingsProvider>.value(
                  value: settingsProvider),
              ChangeNotifierProvider<TasksProvider>.value(value: tasksProvider),
              ChangeNotifierProvider<PremiumEntitlementManager>.value(
                  value: entitlement),
              ProxyProvider<PremiumEntitlementManager, FeatureAccess>(
                update: (_, m, __) => DefaultFeatureAccess(m),
              ),
            ],
            child: MaterialApp(
              home: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () {
                    Navigator.of(ctx).push(
                      MaterialPageRoute(
                        builder: (_) => NoteEditorScreen(note: initialNote),
                      ),
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        final sdeState = tester.state<NewSingleDocumentEditorState>(
            find.byType(NewSingleDocumentEditor));
        final bodyController = sdeState.getSegmentController(1)!;
        await tester.enterText(
          find.byWidgetPredicate(
            (w) => w is TextField && w.controller == bodyController,
          ),
          'EditedUniqueToken99',
        );
        await tester.pump();

        // Exit via liquid glass back button and allow SQLite write to finish cleanly.
        await tester.tap(find.byType(QuickNotesLiquidGlassBackButton));
        await tester.pump();
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 300));
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // Simulate fresh reload from SQLite.
        late NotesProvider reloadedProvider;
        await tester.runAsync(() async {
          WidgetDataAdapter.instance.resetForTesting();
          reloadedProvider = NotesProvider(
            notesRepository: SqliteNotesRepository(),
            foldersRepository: SqliteFoldersRepository(),
          );
          await reloadedProvider.loadNotes();
        });

        expect(reloadedProvider.notes.length, equals(1));
        final persisted = reloadedProvider.notes.first;
        expect(persisted.content.contains('EditedUniqueToken99'), isTrue);
        expect(persisted.previewText.contains('EditedUniqueToken99'), isTrue);
        expect(persisted.previewText.contains('InitialParagraph'), isFalse);

        // Unmount NoteEditorScreen before mounting SearchScreen.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        // SearchScreen discovers the newly added body token & renders SearchNoteCard with updated preview.
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<NotesProvider>.value(
                  value: reloadedProvider),
              ChangeNotifierProvider<SettingsProvider>.value(
                  value: settingsProvider),
              ChangeNotifierProvider<TasksProvider>.value(value: tasksProvider),
              ChangeNotifierProvider<PremiumEntitlementManager>.value(
                  value: entitlement),
              ProxyProvider<PremiumEntitlementManager, FeatureAccess>(
                update: (_, m, __) => DefaultFeatureAccess(m),
              ),
            ],
            child: const MaterialApp(home: SearchScreen()),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        await tester.enterText(
          find.descendant(
            of: find.byType(SearchScreen),
            matching: find.byType(TextField),
          ),
          'EditedUniqueToken99',
        );
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.byType(SearchNoteCard), findsOneWidget);
        expect(find.textContaining('EditedUniqueToken99'), findsWidgets);

        // Verify Home NotesStackWidget & NoteCard render the updated preview.
        final summary = reloadedProvider.notesSummary.first;
        expect(summary.previewText.contains('EditedUniqueToken99'), isTrue);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<NotesProvider>.value(
                  value: reloadedProvider),
              ChangeNotifierProvider<SettingsProvider>.value(
                  value: settingsProvider),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: Column(
                    children: [
                      NotesStackWidget(
                        notes: reloadedProvider.notes,
                        onEdit: (_) {},
                      ),
                      NoteCard(
                        note: summary,
                        onTap: () {},
                        onPinToggle: () {},
                        onFavoriteToggle: () {},
                        onDelete: () {},
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.byType(NotesStackWidget), findsOneWidget);
        expect(find.byType(NoteCard), findsOneWidget);
        expect(find.textContaining('EditedUniqueToken99'), findsNWidgets(2));

        // Dispose widget tree and drain any sqflite / editor fake timers.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 11));
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 50));
          WidgetDataAdapter.instance.resetForTesting();
        });
      },
    );

    test(
      'Locked note safeguard: NotesProvider.updateNote never persists plaintext previewText to SQLite',
      () async {
        secureStore.clear();
        await VaultService.instance.setVaultPin('1234');

        final provider =
            await createFreshSessionAndProvider('usr_locked_preview_1');
        expect(await provider.unlockVault('1234'), isTrue);

        await provider.addNote(
          title: 'Vault Secret',
          content: 'InitialSecretBody',
          colorIndex: 0,
          tags: const [],
          attachments: const [],
          isLocked: true,
        );

        final unlockedNote = provider.notes.first;
        expect(unlockedNote.content, equals('InitialSecretBody'));

        // Simulate editing unlocked note cleanly -> NotesProvider.updateNote re-encrypts before SQLite write.
        final editedUnlocked = unlockedNote.copyWith(
          content: 'UpdatedPlaintextSecretToken',
        );
        expect(
          editedUnlocked.previewText,
          equals('UpdatedPlaintextSecretToken'),
        );

        await provider.updateNote(editedUnlocked);

        // Inspect raw SQLite row directly: neither content nor previewText contains plaintext!
        final rawNote =
            await SqliteNotesRepository().getNoteById(unlockedNote.id);
        expect(rawNote, isNotNull);
        expect(rawNote!.content, isNot(contains('UpdatedPlaintextSecretToken')));
        expect(rawNote.previewText, isEmpty);
        expect(
          rawNote.previewText,
          isNot(contains('UpdatedPlaintextSecretToken')),
        );

        // Reload while vault is locked -> scrubbed preview only, plaintext unexposed!
        final lockedProvider = NotesProvider(
          notesRepository: SqliteNotesRepository(),
          foldersRepository: SqliteFoldersRepository(),
        );
        await lockedProvider.loadNotes();
        expect(lockedProvider.notes.first.title, equals('🔐 Locked Note'));
        expect(
          lockedProvider.notes.first.previewText,
          equals('[Unlocked with authentication]'),
        );
        expect(
          lockedProvider.notesSummary.first.previewText,
          equals('[Unlocked with authentication]'),
        );

        // Unlock vault -> decrypted plaintext restores cleanly.
        expect(await lockedProvider.unlockVault('1234'), isTrue);
        expect(
          lockedProvider.notes.first.previewText,
          equals('UpdatedPlaintextSecretToken'),
        );
        expect(
          lockedProvider.notesSummary.first.previewText,
          equals('UpdatedPlaintextSecretToken'),
        );

        // Clean up SQLite singleton state so subsequent suites open cleanly if needed.
        await DatabaseService.instance.database;
      },
    );
  });
}
