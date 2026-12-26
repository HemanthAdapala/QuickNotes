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
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/widget_data_adapter.dart';
import 'package:quick_notes/views/screens/note_editor_screen.dart';
import 'package:quick_notes/views/widgets/new_single_document_editor.dart';
import 'package:quick_notes/views/widgets/notes_stack_widget.dart';
import 'package:quick_notes/views/widgets/quick_notes_liquid_glass_back_button.dart';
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

    tempDir = Directory.systemTemp.createTempSync('qn_fix_a_reg_');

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

  testWidgets(
    'Fix A: Literal underscores and asterisks survive save, reopen, and Home NotesStackWidget preview alongside paired formatting',
    (WidgetTester tester) async {
      late NotesProvider notesProvider;
      late Note initialNote;
      late SettingsProvider settingsProvider;
      late _StubTasksProvider tasksProvider;
      late PremiumEntitlementManager entitlement;

      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({
          'has_completed_onboarding': true,
          'session_type': 'offline',
          'active_user_id': 'usr_fix_a_preview_1',
        });
        final sessionManager = SessionManager();
        await sessionManager.init();
        await sessionManager.saveSession(
          userId: 'usr_fix_a_preview_1',
          sessionType: SessionType.offline,
        );
        notesProvider = NotesProvider(
          notesRepository: SqliteNotesRepository(),
          foldersRepository: SqliteFoldersRepository(),
        );
        WidgetDataAdapter.instance.resetForTesting();
        await notesProvider.loadNotes();
        await notesProvider.addNote(
          title: 'Fix A EndToEnd',
          content: 'Initial line',
          colorIndex: 0,
          tags: const [],
          attachments: const [],
        );
        initialNote = notesProvider.notes.first;
        settingsProvider = SettingsProvider();
        tasksProvider = _StubTasksProvider();
        entitlement = PremiumEntitlementManager();
      });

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
                child: const Text('OpenFixA'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OpenFixA'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final sdeState = tester.state<NewSingleDocumentEditorState>(
          find.byType(NewSingleDocumentEditor));
      final bodyController = sdeState.getSegmentController(0)!;
      const editedBody = 'PREVIEW_A snake_case_token 2 * 3 **bold** _italic_';
      await tester.enterText(
        find.byWidgetPredicate(
          (w) => w is TextField && w.controller == bodyController,
        ),
        editedBody,
      );
      await tester.pump();

      await tester.tap(find.byType(QuickNotesLiquidGlassBackButton));
      await tester.pump();
      for (int attempt = 0; attempt < 40; attempt++) {
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 100));
        });
        await tester.pump(const Duration(milliseconds: 50));
        if (find.byType(NoteEditorScreen).evaluate().isEmpty &&
            notesProvider.notes.isNotEmpty &&
            notesProvider.notes.first.previewText != 'Initial line') {
          break;
        }
      }

      final savedNote = notesProvider.notes.first;
      expect(savedNote.previewText,
          equals('PREVIEW_A snake_case_token 2 * 3 bold italic'));

      // Reopen the saved note and verify PREVIEW_A, snake_case_token, 2 * 3 are intact and unstyled.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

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
            home: NoteEditorScreen(note: savedNote),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final reopenedSde = tester.state<NewSingleDocumentEditorState>(
          find.byType(NewSingleDocumentEditor));
      final reopenedSegCtrl = reopenedSde.getSegmentController(0)!;
      expect(reopenedSegCtrl.text,
          equals('PREVIEW_A snake_case_token 2 * 3 bold italic'));
      expect(reopenedSegCtrl.parent.styledChars[0].style.italic, isFalse);
      final boldCharIdx = reopenedSegCtrl.text.indexOf('bold');
      expect(
          reopenedSegCtrl.parent.styledChars[boldCharIdx].style.bold, isTrue);
      final italicCharIdx = reopenedSegCtrl.text.indexOf('italic');
      expect(reopenedSegCtrl.parent.styledChars[italicCharIdx].style.italic,
          isTrue);

      // Verify Home NotesStackWidget renders literal tokens cleanly.
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<NotesProvider>.value(value: notesProvider),
            ChangeNotifierProvider<SettingsProvider>.value(
                value: settingsProvider),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: NotesStackWidget(
                notes: notesProvider.notes,
                onEdit: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(
        find.text('PREVIEW_A snake_case_token 2 * 3 bold italic'),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 11));
      await tester.runAsync(() async {
        await Future.delayed(const Duration(milliseconds: 50));
        WidgetDataAdapter.instance.resetForTesting();
      });
    },
  );
}
