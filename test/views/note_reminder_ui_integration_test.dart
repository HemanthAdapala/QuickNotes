import 'dart:async';
import 'dart:io';

import 'package:audioplayers_platform_interface/audioplayers_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/premium/premium.dart';
import 'package:quick_notes/providers/notes_provider.dart';
import 'package:quick_notes/providers/settings_provider.dart';
import 'package:quick_notes/providers/tasks_provider.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/services/note_notification_id_store.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/views/screens/note_editor_screen.dart';
import 'package:quick_notes/views/widgets/export_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz;

class _InMemoryNotesRepository implements NotesRepository {
  final Map<String, Note> storage = {};

  @override
  Future<List<Note>> getNotes() async =>
      storage.values.where((n) => !n.isDeleted).toList();

  @override
  Future<List<Note>> getTrashNotes() async =>
      storage.values.where((n) => n.isDeleted).toList();

  @override
  Future<Note?> getNoteById(String id) async => storage[id];

  @override
  Future<int> insertNote(Note note) async {
    storage[note.id] = note;
    return 1;
  }

  @override
  Future<int> updateNote(Note note) async {
    storage[note.id] = note;
    return 1;
  }

  @override
  Future<int> trashNote(String id) async {
    final note = storage[id];
    if (note != null) {
      storage[id] = note.copyWith(
        isDeleted: true,
        deletedAt: DateTime.now(),
      );
      return 1;
    }
    return 0;
  }

  @override
  Future<int> restoreNote(String id) async {
    final note = storage[id];
    if (note != null) {
      storage[id] = note.copyWith(isDeleted: false);
      return 1;
    }
    return 0;
  }

  @override
  Future<int> deleteNote(String id) async {
    storage.remove(id);
    return 1;
  }

  @override
  Future<int> emptyTrash() async {
    storage.removeWhere((_, v) => v.isDeleted);
    return 1;
  }

  @override
  Future<List<Note>> searchNotes(String query) async => [];

  @override
  Future<List<Note>> queryHabits() async => [];

  @override
  Future<List<Map<String, dynamic>>> queryNotesSummaryPaged({
    String? folderId,
    String? category,
    bool? isFavorite,
    bool? isArchived,
    bool isDeleted = false,
    int limit = 20,
    int offset = 0,
  }) async =>
      [];

  @override
  Future<int> toggleArchive(String id) async => 1;

  @override
  Future<int> toggleFavorite(String id) async => 1;

  @override
  Future<int> togglePin(String id) async => 1;
}

class _InMemoryFoldersRepository implements FoldersRepository {
  final Map<String, Folder> storage = {};

  @override
  Future<List<Folder>> getFolders() async => storage.values.toList();

  @override
  Future<List<Folder>> getTrashFolders() async => [];

  Future<Folder?> getFolderById(String id) async => storage[id];

  @override
  Future<int> insertFolder(Folder folder) async {
    storage[folder.id] = folder;
    return 1;
  }

  @override
  Future<int> updateFolder(Folder folder) async {
    storage[folder.id] = folder;
    return 1;
  }

  @override
  Future<int> trashFolder(String id) async => 1;

  @override
  Future<int> restoreFolder(String id) async => 1;

  @override
  Future<int> deleteFolder(String id) async {
    storage.remove(id);
    return 1;
  }

  Future<int> emptyTrash() async {
    storage.clear();
    return 1;
  }
}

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
  Future<void> setSourceBytes(
    String playerId,
    Uint8List bytes, {
    String? mimeType,
  }) async {}
  @override
  Future<void> setSourceUrl(
    String playerId,
    String url, {
    bool? isLocal,
    String? mimeType,
  }) async {}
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

class _SpyNotesProvider extends NotesProvider {
  _SpyNotesProvider({
    required super.notesRepository,
    required super.foldersRepository,
  });

  int updateNoteCallCount = 0;
  Note? lastUpdatedNote;

  @override
  Future<void> updateNote(Note updatedNote) async {
    updateNoteCallCount++;
    lastUpdatedNote = updatedNote;
    await super.updateNote(updatedNote);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;
  AndroidFlutterLocalNotificationsPlugin.registerWith();
  tz.initializeTimeZones();

  final List<MethodCall> notificationCalls = [];

  late _InMemoryNotesRepository notesRepo;
  late _InMemoryFoldersRepository foldersRepo;
  late _SpyNotesProvider notesProvider;

  setUpAll(() async {
    AudioplayersPlatformInterface.instance = _StubAudioplayersPlatform();
    GlobalAudioplayersPlatformInterface.instance =
        _StubGlobalAudioplayersPlatform();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/permissions/methods'),
      (MethodCall call) async {
        if (call.method == 'checkPermissionStatus') return 1;
        if (call.method == 'requestPermissions') return {17: 1};
        return 1;
      },
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dexterous.com/flutter/local_notifications'),
      (MethodCall call) async {
        notificationCalls.add(call);
        switch (call.method) {
          case 'initialize':
          case 'areNotificationsEnabled':
          case 'canScheduleExactNotifications':
          case 'requestNotificationsPermission':
          case 'requestExactAlarmsPermission':
            return true;
          case 'getNotificationAppLaunchDetails':
            return <String, dynamic>{'notificationLaunchedApp': false};
          case 'pendingNotificationRequests':
            return <Map<String, dynamic>>[];
          default:
            return null;
        }
      },
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('home_widget'),
      (MethodCall call) async => true,
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('class.yiss.home_widget'),
      (MethodCall call) async => true,
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.llfbandit.record/messages'),
      (MethodCall call) async => null,
    );

    SharedPreferences.setMockInitialValues({});
    final session = SessionManager();
    await session.init();
    await session.saveSession(
      userId: 'usr_ui_reminder_test',
      sessionType: SessionType.offline,
    );
  });

  setUp(() async {
    AudioplayersPlatformInterface.instance = _StubAudioplayersPlatform();
    GlobalAudioplayersPlatformInterface.instance =
        _StubGlobalAudioplayersPlatform();
    SharedPreferences.setMockInitialValues({});
    notificationCalls.clear();
    notesRepo = _InMemoryNotesRepository();
    foldersRepo = _InMemoryFoldersRepository();
    notesProvider = _SpyNotesProvider(
      notesRepository: notesRepo,
      foldersRepository: foldersRepo,
    );
  });

  Note makeNote({
    String id = 'note_ui_1',
    DateTime? reminderTime,
  }) {
    final now = DateTime.now();
    return Note(
      id: id,
      title: 'Reminder Test Note',
      content: 'Body content for reminder testing.',
      tags: const [],
      attachments: const [],
      createdAt: now,
      updatedAt: now,
      colorValue: 0xFFFFFFFF,
      category: 'Personal',
      reminderTime: reminderTime,
    );
  }

  Widget buildApp({required Widget child}) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => PremiumEntitlementManager()),
        ProxyProvider<PremiumEntitlementManager, FeatureAccess>(
          update: (_, manager, __) => DefaultFeatureAccess(manager),
        ),
        ChangeNotifierProvider(create: (_) => SettingsProvider()),
        ChangeNotifierProvider<NotesProvider>.value(value: notesProvider),
        ChangeNotifierProvider(create: (_) => TasksProvider()),
      ],
      child: MaterialApp(
        theme: ThemeData.light(),
        darkTheme: ThemeData.dark(),
        home: MediaQuery(
          data: const MediaQueryData(size: Size(412.0, 915.0)),
          child: child,
        ),
      ),
    );
  }

  Future<void> pumpNoteEditor(WidgetTester tester, Note note) async {
    notesRepo.storage[note.id] = note;
    await tester.pumpWidget(buildApp(child: NoteEditorScreen(note: note)));
    await tester.pumpAndSettle();
  }

  Future<void> pumpPushedNoteEditor(WidgetTester tester, Note note) async {
    notesRepo.storage[note.id] = note;
    await tester.pumpWidget(
      buildApp(
        child: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => MediaQuery(
                        data: const MediaQueryData(size: Size(412.0, 915.0)),
                        child: NoteEditorScreen(note: note),
                      ),
                    ),
                  );
                },
                child: const Text('Open Editor'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open Editor'));
    await tester.pumpAndSettle();
  }

  Future<void> openOptionsMenu(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.more_horiz_rounded));
    await tester.pumpAndSettle();
  }

  Future<void> popNoteEditor(WidgetTester tester) async {
    Navigator.of(tester.element(find.byType(NoteEditorScreen))).maybePop();
    await tester.pump();
    for (int attempt = 0; attempt < 60; attempt++) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      });
      await tester.pump(const Duration(milliseconds: 25));
      if (find.byType(NoteEditorScreen).evaluate().isEmpty) {
        break;
      }
    }
    await tester.pumpAndSettle();
  }

  group('Phase 3.3G Minimal Note Reminder UI Integration Tests', () {
    testWidgets(
      '1. Reminder menu item appears (Set Reminder when hasReminder: false, with bell icon)',
      (WidgetTester tester) async {
        await pumpNoteEditor(tester, makeNote(reminderTime: null));

        await openOptionsMenu(tester);

        expect(find.text('Set Reminder'), findsOneWidget);
        expect(find.text('Reminder Set'), findsNothing);
        expect(find.byIcon(Icons.notifications_none_rounded), findsOneWidget);
        expect(
          find.byIcon(Icons.notifications_active_rounded),
          findsNothing,
        );
      },
    );

    testWidgets(
      '2. Tapping Set Reminder invokes the reminder picker (showDatePicker opens)',
      (WidgetTester tester) async {
        await pumpNoteEditor(tester, makeNote(reminderTime: null));

        await openOptionsMenu(tester);
        await tester.tap(find.text('Set Reminder'));
        await tester.pumpAndSettle();

        expect(find.byType(DatePickerDialog), findsOneWidget);
      },
    );

    testWidgets(
      '3. Existing reminder displays the correct menu state (Reminder Set when hasReminder: true, highlighted icon)',
      (WidgetTester tester) async {
        final futureReminder = DateTime.now().add(const Duration(days: 2));
        await pumpNoteEditor(tester, makeNote(reminderTime: futureReminder));

        await openOptionsMenu(tester);

        expect(find.text('Reminder Set'), findsOneWidget);
        expect(find.text('Set Reminder'), findsNothing);

        final iconFinder = find.byIcon(Icons.notifications_active_rounded);
        expect(iconFinder, findsOneWidget);
        final Icon bellIcon = tester.widget<Icon>(iconFinder);
        expect(bellIcon.color, equals(const Color(0xFFD97706)));
      },
    );

    testWidgets(
      '4. Change Reminder in the blurred bottom sheet opens the existing picker (showDatePicker + showTimePicker)',
      (WidgetTester tester) async {
        final futureReminder = DateTime.now().add(const Duration(days: 2));
        await pumpNoteEditor(tester, makeNote(reminderTime: futureReminder));

        await openOptionsMenu(tester);
        await tester.tap(find.text('Reminder Set'));
        await tester.pumpAndSettle();

        expect(find.text('Note Reminder'), findsOneWidget);
        expect(find.text('Change Reminder'), findsOneWidget);
        expect(find.text('Remove Reminder'), findsOneWidget);

        await tester.tap(find.text('Change Reminder'));
        await tester.pumpAndSettle();

        expect(find.byType(DatePickerDialog), findsOneWidget);

        await tester.tap(find.text('OK'));
        await tester.pumpAndSettle();

        expect(find.byType(TimePickerDialog), findsOneWidget);
      },
    );

    testWidgets(
      '5. Remove Reminder in the blurred bottom sheet clears the reminder (Reminder Set reverts to Set Reminder)',
      (WidgetTester tester) async {
        final futureReminder = DateTime.now().add(const Duration(days: 2));
        await pumpNoteEditor(tester, makeNote(reminderTime: futureReminder));

        await openOptionsMenu(tester);
        await tester.tap(find.text('Reminder Set'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('Remove Reminder'));
        await tester.pumpAndSettle();

        await openOptionsMenu(tester);

        expect(find.text('Set Reminder'), findsOneWidget);
        expect(find.text('Reminder Set'), findsNothing);
      },
    );

    testWidgets(
      '6. Saving a removed reminder passes clearReminder: true (PopScope -> updateNote receives reminderTime == null and cancels notification)',
      (WidgetTester tester) async {
        final tempDocsDir = Directory.systemTemp.createTempSync('quicknotes_ui_rem_');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (MethodCall call) async {
            if (call.method == 'getApplicationDocumentsDirectory') {
              return tempDocsDir.path;
            }
            throw MissingPluginException(
              'No implementation for ${call.method}',
            );
          },
        );
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            null,
          );
          try {
            if (tempDocsDir.existsSync()) {
              tempDocsDir.deleteSync(recursive: true);
            }
          } catch (_) {}
        });

        final futureReminder = DateTime.now().add(const Duration(days: 2));
        final note = makeNote(id: 'note_remove_save', reminderTime: futureReminder);
        await tester.runAsync(() async {
          await NoteNotificationIdStore().getOrAllocateId(
            userId: 'usr_ui_reminder_test',
            noteId: note.id,
          );
        });
        await pumpPushedNoteEditor(tester, note);

        await openOptionsMenu(tester);
        await tester.tap(find.text('Reminder Set'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('Remove Reminder'));
        await tester.pumpAndSettle();

        notificationCalls.clear();

        // Trigger PopScope back navigation via back button
        await popNoteEditor(tester);

        expect(notesProvider.updateNoteCallCount, equals(1));
        expect(notesProvider.lastUpdatedNote, isNotNull);
        expect(notesProvider.lastUpdatedNote!.reminderTime, isNull);
        expect(notesRepo.storage[note.id]?.reminderTime, isNull);

        final cancelCalls =
            notificationCalls.where((c) => c.method == 'cancel').toList();
        final scheduleCalls = notificationCalls
            .where((c) => c.method == 'zonedSchedule')
            .toList();
        expect(cancelCalls, isNotEmpty);
        expect(scheduleCalls, isEmpty);
      },
    );

    testWidgets(
      '7. Reopening a saved note preserves its reminder (NoteEditorScreen(note: savedNote) shows Reminder Set)',
      (WidgetTester tester) async {
        final note = makeNote(id: 'note_persist_1', reminderTime: null);
        await pumpPushedNoteEditor(tester, note);

        await openOptionsMenu(tester);
        await tester.tap(find.text('Set Reminder'));
        await tester.pumpAndSettle();

        // Confirm DatePickerDialog
        expect(find.byType(DatePickerDialog), findsOneWidget);
        await tester.tap(find.text('OK'));
        await tester.pumpAndSettle();

        // Confirm TimePickerDialog
        expect(find.byType(TimePickerDialog), findsOneWidget);
        await tester.tap(find.text('OK'));
        await tester.pumpAndSettle();

        // PopScope saves the note via back button
        await popNoteEditor(tester);

        final savedNote = notesRepo.storage[note.id];
        expect(savedNote, isNotNull);
        expect(savedNote!.reminderTime, isNotNull);

        // Reopen NoteEditorScreen with savedNote
        await pumpNoteEditor(tester, savedNote);
        await openOptionsMenu(tester);

        expect(find.text('Reminder Set'), findsOneWidget);
        expect(find.text('Set Reminder'), findsNothing);
      },
    );

    testWidgets(
      '8. Past reminders do not trigger a showDatePicker assertion',
      (WidgetTester tester) async {
        final pastReminder = DateTime.now().subtract(const Duration(days: 5));
        await pumpNoteEditor(tester, makeNote(reminderTime: pastReminder));

        await openOptionsMenu(tester);
        await tester.tap(find.text('Reminder Set'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('Change Reminder'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byType(DatePickerDialog), findsOneWidget);
      },
    );

    testWidgets(
      '9. Opening the picker and cancelling (Cancel) alone does not modify the saved reminder',
      (WidgetTester tester) async {
        final originalReminder = DateTime.now().add(const Duration(days: 3));
        final note = makeNote(
          id: 'note_cancel_picker',
          reminderTime: originalReminder,
        );
        await pumpPushedNoteEditor(tester, note);

        await openOptionsMenu(tester);
        await tester.tap(find.text('Reminder Set'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('Change Reminder'));
        await tester.pumpAndSettle();

        expect(find.byType(DatePickerDialog), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();

        // Menu still reflects original reminder
        await openOptionsMenu(tester);
        expect(find.text('Reminder Set'), findsOneWidget);

        // Close menu and pop back
        await tester.tapAt(const Offset(100, 500));
        await tester.pumpAndSettle();
        await popNoteEditor(tester);

        expect(notesProvider.updateNoteCallCount, equals(0));
        expect(
          notesRepo.storage[note.id]?.reminderTime,
          equals(originalReminder),
        );
      },
    );

    testWidgets(
      '10. Existing popup actions (Pin Note, Add Favorite, Find in Note, Export & Share, Delete Note) continue working alongside the 6th reminder item',
      (WidgetTester tester) async {
        await pumpNoteEditor(tester, makeNote(reminderTime: null));

        // Verify all 6 items are present
        await openOptionsMenu(tester);
        expect(find.text('Pin Note'), findsOneWidget);
        expect(find.text('Add Favorite'), findsOneWidget);
        expect(find.text('Find in Note'), findsOneWidget);
        expect(find.text('Set Reminder'), findsOneWidget);
        expect(find.text('Export & Share'), findsOneWidget);
        expect(find.text('Delete Note'), findsOneWidget);

        // Pin Note -> Unpin Note
        await tester.tap(find.text('Pin Note'));
        await tester.pumpAndSettle();
        await openOptionsMenu(tester);
        expect(find.text('Unpin Note'), findsOneWidget);

        // Add Favorite -> Remove Favorite
        await tester.tap(find.text('Add Favorite'));
        await tester.pumpAndSettle();
        await openOptionsMenu(tester);
        expect(find.text('Remove Favorite'), findsOneWidget);

        // Export & Share -> opens ExportDialog (menu is already open)
        await tester.tap(find.text('Export & Share'));
        await tester.pumpAndSettle();
        expect(find.byType(ExportDialog), findsOneWidget);
        Navigator.of(tester.element(find.byType(ExportDialog))).pop();
        await tester.pumpAndSettle();
        expect(find.byType(ExportDialog), findsNothing);

        // Delete Note -> opens delete confirmation dialog
        await openOptionsMenu(tester);
        await tester.tap(find.text('Delete Note'));
        await tester.pumpAndSettle();
        expect(find.byType(Dialog), findsOneWidget);
        Navigator.of(tester.element(find.byType(Dialog))).pop();
        await tester.pumpAndSettle();

        // Find in Note -> opens search bar
        await openOptionsMenu(tester);
        await tester.tap(find.text('Find in Note'));
        await tester.pumpAndSettle();
        expect(find.text('Find in note...'), findsOneWidget);
      },
    );
  });
}
