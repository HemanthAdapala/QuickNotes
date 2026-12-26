import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/notification_action.dart';
import 'package:quick_notes/models/notification_payload.dart';
import 'package:quick_notes/models/notification_type.dart';
import 'package:quick_notes/models/reminder_mode.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/providers/notes_provider.dart';
import 'package:quick_notes/providers/settings_provider.dart';
import 'package:quick_notes/providers/tasks_provider.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/services/android_reminder_scheduler.dart';
import 'package:quick_notes/services/note_notification_id_store.dart';
import 'package:quick_notes/services/notification_action_handler.dart';
import 'package:quick_notes/services/notification_id_manager.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/task_engine.dart';
import 'package:quick_notes/views/screens/home_screen.dart';
import 'package:quick_notes/views/screens/note_editor_screen.dart';

class _InMemoryNotesRepository implements NotesRepository {
  final Map<String, Note> _notes = {};

  void seed(Note note) {
    _notes[note.id] = note;
  }

  @override
  Future<List<Note>> getNotes() async =>
      _notes.values.where((n) => !n.isDeleted).toList();

  @override
  Future<List<Note>> getTrashNotes() async =>
      _notes.values.where((n) => n.isDeleted).toList();

  @override
  Future<Note?> getNoteById(String id) async => _notes[id];

  @override
  Future<List<Map<String, dynamic>>> queryNotesSummaryPaged({
    String? folderId,
    String? category,
    bool? isFavorite,
    bool? isArchived,
    bool isDeleted = false,
    int limit = 20,
    int offset = 0,
  }) async {
    return _notes.values
        .where((n) => n.isDeleted == isDeleted)
        .skip(offset)
        .take(limit)
        .map((n) => n.toMap())
        .toList();
  }

  @override
  Future<List<Note>> queryHabits() async =>
      _notes.values.where((n) => n.isHabit && !n.isDeleted).toList();

  @override
  Future<List<Note>> searchNotes(String query) async => _notes.values
      .where((n) =>
          !n.isDeleted &&
          (n.title.contains(query) || n.content.contains(query)))
      .toList();

  @override
  Future<int> insertNote(Note note) async {
    _notes[note.id] = note;
    return 1;
  }

  @override
  Future<int> updateNote(Note note) async {
    _notes[note.id] = note;
    return 1;
  }

  @override
  Future<int> togglePin(String id) async {
    final existing = _notes[id];
    if (existing == null) return 0;
    _notes[id] = existing.copyWith(isPinned: !existing.isPinned);
    return 1;
  }

  @override
  Future<int> toggleFavorite(String id) async {
    final existing = _notes[id];
    if (existing == null) return 0;
    _notes[id] = existing.copyWith(isFavorite: !existing.isFavorite);
    return 1;
  }

  @override
  Future<int> toggleArchive(String id) async {
    final existing = _notes[id];
    if (existing == null) return 0;
    _notes[id] = existing.copyWith(isArchived: !existing.isArchived);
    return 1;
  }

  @override
  Future<int> trashNote(String id) async {
    final existing = _notes[id];
    if (existing == null) return 0;
    _notes[id] = existing.copyWith(isDeleted: true);
    return 1;
  }

  @override
  Future<int> restoreNote(String id) async {
    final existing = _notes[id];
    if (existing == null) return 0;
    _notes[id] = existing.copyWith(isDeleted: false);
    return 1;
  }

  @override
  Future<int> deleteNote(String id) async {
    return _notes.remove(id) != null ? 1 : 0;
  }

  @override
  Future<int> emptyTrash() async {
    final trashed = _notes.values.where((n) => n.isDeleted).map((n) => n.id).toList();
    for (final id in trashed) {
      _notes.remove(id);
    }
    return trashed.length;
  }
}

class _InMemoryFoldersRepository implements FoldersRepository {
  final Map<String, Folder> _folders = {};

  @override
  Future<List<Folder>> getFolders() async =>
      _folders.values.where((f) => !f.isDeleted).toList();

  @override
  Future<List<Folder>> getTrashFolders() async =>
      _folders.values.where((f) => f.isDeleted).toList();

  @override
  Future<int> insertFolder(Folder folder) async {
    _folders[folder.id] = folder;
    return 1;
  }

  @override
  Future<int> updateFolder(Folder folder) async {
    _folders[folder.id] = folder;
    return 1;
  }

  @override
  Future<int> trashFolder(String id) async => 1;

  @override
  Future<int> restoreFolder(String id) async => 1;

  @override
  Future<int> deleteFolder(String id) async {
    _folders.remove(id);
    return 1;
  }
}

class _InMemoryTasksRepository implements TasksRepository {
  final Map<String, TaskItem> _tasks = {};
  int _nextId = 100;

  void seed(TaskItem task) {
    _tasks[task.id] = task;
  }

  @override
  Future<List<TaskItem>> getTasks() async =>
      _tasks.values.where((t) => !t.isDeleted).toList();

  @override
  Future<List<TaskItem>> getTasksForDate(DateTime date) async => getTasks();

  @override
  Future<List<TaskItem>> getTrashTasks() async =>
      _tasks.values.where((t) => t.isDeleted).toList();

  @override
  Future<int> insertTask(TaskItem task) async {
    _tasks[task.id] = task;
    return 1;
  }

  @override
  Future<int> updateTask(TaskItem task) async {
    _tasks[task.id] = task;
    return 1;
  }

  @override
  Future<int> trashTask(String id) async {
    final existing = _tasks[id];
    if (existing == null) return 0;
    _tasks[id] = existing.copyWith(isDeleted: true);
    return 1;
  }

  @override
  Future<int> restoreTask(String id) async {
    final existing = _tasks[id];
    if (existing == null) return 0;
    _tasks[id] = existing.copyWith(isDeleted: false);
    return 1;
  }

  @override
  Future<int> deleteTask(String id) async => _tasks.remove(id) != null ? 1 : 0;

  @override
  Future<int> emptyTrash() async => 0;

  @override
  Future<int> generateUniqueNotificationId() async => _nextId++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const MethodChannel notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const MethodChannel pathProviderChannel =
      MethodChannel('plugins.flutter.io/path_provider');
  const MethodChannel secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const MethodChannel permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  const MethodChannel homeWidgetChannel =
      MethodChannel('home_widget');

  late Directory tempDir;
  late List<MethodCall> notificationCalls;
  late Map<String, String> secureStorageMap;
  late bool notificationsEnabled;
  late bool exactAlarmsAllowed;
  late List<Map<String, dynamic>> pendingRequests;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('quicknotes_phase3_3a_');
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    AndroidReminderScheduler().resetForTesting();
    NotificationActionHandler.resetForTesting();
    SessionManager().resetForTesting();

    SharedPreferences.setMockInitialValues({});
    notificationCalls = [];
    secureStorageMap = {};
    notificationsEnabled = true;
    exactAlarmsAllowed = true;
    pendingRequests = [];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      return tempDir.path;
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (call) async {
      final args = call.arguments is Map
          ? Map<String, dynamic>.from(call.arguments as Map)
          : <String, dynamic>{};
      final key = args['key'] as String?;
      switch (call.method) {
        case 'read':
          return key != null ? secureStorageMap[key] : null;
        case 'write':
          if (key != null && args['value'] != null) {
            secureStorageMap[key] = args['value'] as String;
          }
          return null;
        case 'delete':
          if (key != null) secureStorageMap.remove(key);
          return null;
        case 'deleteAll':
          secureStorageMap.clear();
          return null;
        case 'containsKey':
          return key != null && secureStorageMap.containsKey(key);
        default:
          return null;
      }
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionChannel, (call) async {
      switch (call.method) {
        case 'checkPermissionStatus':
          return 1; // PermissionStatus.granted
        case 'requestPermissions':
          final perms = (call.arguments as List?)?.cast<int>() ?? const <int>[];
          return <int, int>{for (final perm in perms) perm: 1};
        default:
          return null;
      }
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(homeWidgetChannel, (call) async => null);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, (MethodCall call) async {
      notificationCalls.add(call);
      switch (call.method) {
        case 'initialize':
          return true;
        case 'getNotificationAppLaunchDetails':
          return <String, dynamic>{'notificationLaunchedApp': false};
        case 'createNotificationChannel':
        case 'deleteNotificationChannel':
          return null;
        case 'areNotificationsEnabled':
          return notificationsEnabled;
        case 'canScheduleExactNotifications':
          return exactAlarmsAllowed;
        case 'zonedSchedule':
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final id = args['id'] as int;
          pendingRequests.removeWhere((item) => item['id'] == id);
          pendingRequests.add({
            'id': id,
            'title': args['title'],
            'body': args['body'],
            'payload': args['payload'],
          });
          return null;
        case 'cancel':
          final args = call.arguments;
          final int? id = args is Map ? args['id'] as int? : args as int?;
          if (id != null) {
            pendingRequests.removeWhere((item) => item['id'] == id);
          }
          return null;
        case 'pendingNotificationRequests':
          return List<Map<String, dynamic>>.from(pendingRequests);
        default:
          return null;
      }
    });

    await SessionManager().saveSession(
      userId: 'user-a',
      sessionType: SessionType.offline,
    );
  });

  tearDown(() async {
    AndroidReminderScheduler().resetForTesting();
    NotificationActionHandler.resetForTesting();
    SessionManager().resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(homeWidgetChannel, null);
    debugDefaultTargetPlatformOverride = null;
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('Gate 4 Phase 3.3A: Note Notification Foundation', () {
    test('1. Deterministic note ID allocation across calls', () async {
      final store = NoteNotificationIdStore(customDocumentsDir: tempDir);
      final seed1 = NoteNotificationIdStore.computeDeterministicSeed(
        userId: 'user-a',
        noteId: 'note-101',
      );
      final seed2 = NoteNotificationIdStore.computeDeterministicSeed(
        userId: 'user-a',
        noteId: 'note-101',
      );
      expect(seed1, equals(seed2));

      final id1 = await store.getOrAllocateId(
        userId: 'user-a',
        noteId: 'note-101',
      );
      final id2 = await store.getOrAllocateId(
        userId: 'user-a',
        noteId: 'note-101',
      );
      expect(id1, equals(seed1));
      expect(id2, equals(id1));
    });

    test('2. Collision probing skips occupied slot without overwriting', () async {
      const userId = 'user-collision';
      const targetNoteId = 'note-target';
      final seed = NoteNotificationIdStore.computeDeterministicSeed(
        userId: userId,
        noteId: targetNoteId,
      );

      final safeUserId = NoteNotificationIdStore.sanitizeUserId(userId);
      final file = File(p.join(tempDir.path, 'note_notification_ids_$safeUserId.json'));
      file.writeAsStringSync(jsonEncode({'existing-note': seed}));

      final store = NoteNotificationIdStore(customDocumentsDir: tempDir);
      final allocated = await store.getOrAllocateId(
        userId: userId,
        noteId: targetNoteId,
      );

      final expectedNext = seed == NoteNotificationIdStore.maxNoteId
          ? NoteNotificationIdStore.minNoteId
          : seed + 1;
      expect(allocated, equals(expectedNext));
      expect(allocated, isNot(equals(seed)));
      expect(
        allocated,
        inInclusiveRange(
          NoteNotificationIdStore.minNoteId,
          NoteNotificationIdStore.maxNoteId,
        ),
      );

      final all = await store.getAllMappings(userId: userId);
      expect(all['existing-note'], equals(seed));
      expect(all[targetNoteId], equals(allocated));
    });

    test(
        '3. Persistence across restarts & removeNoteId only on permanent delete (not trash)',
        () async {
      final store1 = NoteNotificationIdStore(customDocumentsDir: tempDir);
      final allocated = await store1.getOrAllocateId(
        userId: 'user-a',
        noteId: 'note-persist',
      );

      // Simulate restart with a new store instance pointing to the same directory.
      final store2 = NoteNotificationIdStore(customDocumentsDir: tempDir);
      expect(
        await store2.getExistingId(userId: 'user-a', noteId: 'note-persist'),
        equals(allocated),
      );
      expect(
        await store2.getOrAllocateId(userId: 'user-a', noteId: 'note-persist'),
        equals(allocated),
      );

      // Verify NotesProvider.trashNote cancels notification but keeps mapping,
      // while NotesProvider.deleteNote removes the mapping.
      final notesRepo = _InMemoryNotesRepository();
      final foldersRepo = _InMemoryFoldersRepository();
      final note = Note(
        id: 'note-persist',
        userId: 'user-a',
        title: 'Persist Note',
        content: 'Body',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        reminderTime: DateTime.now().add(const Duration(hours: 2)),
      );
      notesRepo.seed(note);

      final provider = NotesProvider(
        notesRepository: notesRepo,
        foldersRepository: foldersRepo,
        scheduler: AndroidReminderScheduler(),
        noteIdStore: store2,
      );
      await provider.loadNotes();

      await provider.trashNote('note-persist');
      expect(
        await store2.getExistingId(userId: 'user-a', noteId: 'note-persist'),
        equals(allocated),
      );

      await provider.deleteNote('note-persist');
      expect(
        await store2.getExistingId(userId: 'user-a', noteId: 'note-persist'),
        isNull,
      );
      provider.dispose();
    });

    test('4. Per-user ID separation isolates mappings in separate files', () async {
      final store = NoteNotificationIdStore(customDocumentsDir: tempDir);
      final idA = await store.getOrAllocateId(userId: 'user/A', noteId: 'shared-note');
      final idB = await store.getOrAllocateId(userId: 'user/B', noteId: 'shared-note');

      final fileA = File(p.join(
          tempDir.path, 'note_notification_ids_${NoteNotificationIdStore.sanitizeUserId('user/A')}.json'));
      final fileB = File(p.join(
          tempDir.path, 'note_notification_ids_${NoteNotificationIdStore.sanitizeUserId('user/B')}.json'));
      expect(fileA.existsSync(), isTrue);
      expect(fileB.existsSync(), isTrue);

      final mapA = await store.getAllMappings(userId: 'user/A');
      final mapB = await store.getAllMappings(userId: 'user/B');
      expect(mapA, equals({'shared-note': idA}));
      expect(mapB, equals({'shared-note': idB}));

      await store.removeNoteId(userId: 'user/A', noteId: 'shared-note');
      expect(await store.getExistingId(userId: 'user/A', noteId: 'shared-note'), isNull);
      expect(await store.getExistingId(userId: 'user/B', noteId: 'shared-note'), equals(idB));
    });

    test('5. Note/task ID range separation is strictly disjoint', () async {
      const maxTaskHorizonId =
          NotificationIdManager.horizonOffset2 + NotificationIdManager.maxBaseId;
      expect(NoteNotificationIdStore.minNoteId, equals(2100000001));
      expect(NoteNotificationIdStore.maxNoteId, equals(2147483647));
      expect(maxTaskHorizonId, equals(2100000000));
      expect(NoteNotificationIdStore.minNoteId, greaterThan(maxTaskHorizonId));

      final store = NoteNotificationIdStore(customDocumentsDir: tempDir);
      for (var i = 0; i < 20; i++) {
        final id = await store.getOrAllocateId(
          userId: 'user-$i',
          noteId: 'note-$i',
        );
        expect(
          id,
          inInclusiveRange(
            NoteNotificationIdStore.minNoteId,
            NoteNotificationIdStore.maxNoteId,
          ),
        );
        expect(id, greaterThan(maxTaskHorizonId));
        expect(NotificationIdManager.resolveBaseId(id), equals(id));
      }
    });

    test('6. Direct note cancellation issues single cancel call for exact ID', () async {
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();
      notificationCalls.clear();

      const noteNotifId = 2100000555;
      await scheduler.cancelNoteReminder(noteNotifId);

      final cancelCalls =
          notificationCalls.where((c) => c.method == 'cancel').toList();
      expect(cancelCalls, hasLength(1));
      final args = cancelCalls.single.arguments;
      final cancelledId = args is Map ? args['id'] as int? : args as int?;
      expect(cancelledId, equals(noteNotifId));
    });

    test('7. cancelNoteReminder never cancels task horizon IDs', () async {
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();
      notificationCalls.clear();

      const noteNotifId = 2100000777;
      await scheduler.cancelNoteReminder(noteNotifId);

      final cancelCalls =
          notificationCalls.where((c) => c.method == 'cancel').toList();
      expect(cancelCalls, hasLength(1));

      final horizonIds = NotificationIdManager.getAllAssociatedIds(noteNotifId)
          .where((id) => id != noteNotifId)
          .toSet();
      expect(horizonIds, isNotEmpty);

      for (final call in cancelCalls) {
        final args = call.arguments;
        final id = args is Map ? args['id'] as int? : args as int?;
        expect(horizonIds.contains(id), isFalse);
      }
    });

    test('8. Structured note payload serialization round-trips cleanly', () {
      final payload = NotificationPayload.note(
        noteId: 'note-42',
        userId: 'user-a',
        notificationId: 2100000042,
      );
      final encoded = payload.jsonEncodePayload();
      final decoded = NotificationPayload.tryDecode(encoded);

      expect(decoded, isNotNull);
      expect(decoded!.type, equals(NotificationType.note));
      expect(decoded.noteId, equals('note-42'));
      expect(decoded.targetNoteId, equals('note-42'));
      expect(decoded.userId, equals('user-a'));
      expect(decoded.notificationId, equals(2100000042));
    });

    test('9. Legacy task payload compatibility decodes to NotificationType.task', () {
      final decoded = NotificationPayload.tryDecode('{"taskId": "t-1"}');
      expect(decoded, isNotNull);
      expect(decoded!.type, equals(NotificationType.task));
      expect(decoded.taskId, equals('t-1'));
    });

    test('10. Malformed payload rejection returns null', () {
      expect(NotificationPayload.tryDecode(null), isNull);
      expect(NotificationPayload.tryDecode(''), isNull);
      expect(NotificationPayload.tryDecode('   '), isNull);
      expect(NotificationPayload.tryDecode('not-json'), isNull);
      expect(NotificationPayload.tryDecode('[1, 2, 3]'), isNull);
      expect(
        NotificationPayload.tryDecode('{"type": "unknown", "taskId": "t-1"}'),
        isNull,
      );
      expect(
        NotificationPayload.tryDecode('{"type": "note", "noteId": ""}'),
        isNull,
      );
      expect(
        NotificationPayload.tryDecode('{"type": "note"}'),
        isNull,
      );
      expect(
        NotificationPayload.tryDecode('{"type": "task", "taskId": ""}'),
        isNull,
      );
      expect(
        NotificationPayload.tryDecode('{"taskId": "   "}'),
        isNull,
      );
    });

    test(
        '11. Cross-account notification rejection in foreground and background note rejection',
        () async {
      final emitted = <NotificationPayload>[];
      final sub = NotificationActionHandler.foregroundStream.listen(emitted.add);
      addTearDown(sub.cancel);

      final crossUserNotePayload = NotificationPayload.note(
        noteId: 'note-other-user',
        userId: 'user-b',
        notificationId: 2100000999,
      ).jsonEncodePayload();

      NotificationActionHandler.handleForegroundResponse(
        NotificationResponse(
          notificationResponseType: NotificationResponseType.selectedNotification,
          id: 2100000999,
          payload: crossUserNotePayload,
        ),
      );
      await pumpEventQueue();
      expect(emitted, isEmpty);
      expect(NotificationActionHandler.peekLastLaunchedPayload(), isNull);

      final bgOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: 2100000999,
          actionId: 'action_done',
          payload: NotificationPayload.note(
            noteId: 'note-a',
            userId: 'user-a',
            notificationId: 2100000999,
          ).jsonEncodePayload(),
        ),
      );
      expect(bgOutcome.status, equals(BackgroundActionOutcomeStatus.invalidPayload));
    });

    test('13. Task notifications still route to TasksProvider while note notifications are ignored',
        () async {
      final tasksRepo = _InMemoryTasksRepository();
      final task = TaskItem(
        id: 'task-route-1',
        userId: 'user-a',
        title: 'Task Route',
        description: 'Desc',
        dueDate: DateTime.now().add(const Duration(hours: 1)),
        priority: 'High',
        status: TaskStatus.waiting,
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
        reminderTime: DateTime.now().add(const Duration(hours: 1)),
        notificationId: 501,
      );
      tasksRepo.seed(task);

      final tasksProvider = TasksProvider(
        engine: TaskEngine(
          repository: tasksRepo,
          scheduler: AndroidReminderScheduler(),
        ),
      );
      await tasksProvider.loadTasks();

      // Send a note notification first — TasksProvider must ignore it.
      NotificationActionHandler.handleForegroundResponse(
        NotificationResponse(
          notificationResponseType: NotificationResponseType.selectedNotification,
          id: 2100000888,
          payload: NotificationPayload.note(
            noteId: 'task-route-1', // even if ID collides as string
            userId: 'user-a',
            notificationId: 2100000888,
          ).jsonEncodePayload(),
        ),
      );
      await pumpEventQueue();
      expect(tasksProvider.highlightedTaskId, isNull);

      // Send a task notification — TasksProvider consumes it and highlights task.
      NotificationActionHandler.handleForegroundResponse(
        NotificationResponse(
          notificationResponseType: NotificationResponseType.selectedNotification,
          id: 501,
          payload: const NotificationPayload(
            type: NotificationType.task,
            taskId: 'task-route-1',
            action: NotificationAction.open,
            userId: 'user-a',
            notificationId: 501,
          ).jsonEncodePayload(),
        ),
      );
      await pumpEventQueue();
      expect(tasksProvider.highlightedTaskId, equals('task-route-1'));
      tasksProvider.dispose();
    });

    test('14. Duplicate notification tap protection emits only once for rapid duplicate taps',
        () async {
      final emitted = <NotificationPayload>[];
      final sub = NotificationActionHandler.foregroundStream.listen(emitted.add);
      addTearDown(sub.cancel);

      final payloadJson = NotificationPayload.note(
        noteId: 'note-dup-1',
        userId: 'user-a',
        notificationId: 2100000321,
      ).jsonEncodePayload();

      final response = NotificationResponse(
        notificationResponseType: NotificationResponseType.selectedNotification,
        id: 2100000321,
        payload: payloadJson,
      );

      NotificationActionHandler.handleForegroundResponse(response);
      NotificationActionHandler.handleForegroundResponse(response);
      NotificationActionHandler.handleForegroundResponse(response);
      await pumpEventQueue();

      expect(emitted, hasLength(1));
      expect(emitted.single.targetNoteId, equals('note-dup-1'));
    });

    test('15. Locked-note title and body are redacted in scheduled notifications', () async {
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();
      notificationCalls.clear();

      final futureTime = DateTime.now().add(const Duration(hours: 3));
      final directOk = await scheduler.scheduleNoteReminder(
        notificationId: 2100000444,
        noteId: 'locked-direct',
        userId: 'user-a',
        title: 'Top Secret Title',
        body: 'Top Secret Body Content',
        scheduledDate: futureTime,
        isLocked: true,
      );
      expect(directOk, isTrue);

      final notesRepo = _InMemoryNotesRepository();
      final foldersRepo = _InMemoryFoldersRepository();
      final notesProvider = NotesProvider(
        notesRepository: notesRepo,
        foldersRepository: foldersRepo,
        scheduler: scheduler,
        noteIdStore: NoteNotificationIdStore(customDocumentsDir: tempDir),
      );
      await notesProvider.loadNotes();

      await notesProvider.addNote(
        title: 'Private Journal',
        content: 'Confidential entry',
        colorIndex: 0,
        tags: const [],
        attachments: const [],
        isLocked: true,
        reminderTime: futureTime,
      );

      final zonedCalls =
          notificationCalls.where((c) => c.method == 'zonedSchedule').toList();
      expect(zonedCalls, hasLength(2));
      for (final call in zonedCalls) {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        expect(args['title'], equals('Locked Note'));
        expect(args['body'], equals('Locked note reminder'));
      }
      notesProvider.dispose();
    });

    test(
        '16. Existing Gate 1-3 behaviour: initialize creates all 3 channels and scheduleNoteReminder refuses without exact alarm permission',
        () async {
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      final createdChannels = notificationCalls
          .where((c) => c.method == 'createNotificationChannel')
          .map((c) => Map<String, dynamic>.from(c.arguments as Map)['id'] as String?)
          .toSet();

      expect(
        createdChannels,
        containsAll(<String>[
          AndroidReminderScheduler.notificationChannelIdV3,
          AndroidReminderScheduler.channelId,
          AndroidReminderScheduler.noteReminderChannelId,
        ]),
      );

      notificationCalls.clear();
      exactAlarmsAllowed = false;

      final scheduled = await scheduler.scheduleNoteReminder(
        notificationId: 2100000666,
        noteId: 'note-no-exact',
        userId: 'user-a',
        title: 'Exact Required',
        body: 'Should not fall back to inexact',
        scheduledDate: DateTime.now().add(const Duration(hours: 2)),
      );
      expect(scheduled, isFalse);
      expect(
        notificationCalls.where((c) => c.method == 'zonedSchedule'),
        isEmpty,
      );
    });

    testWidgets(
        '12. Note taps route to Notes tab & open editor, with safe fallback for trashed/missing/other-user notes',
        (tester) async {
      final notesRepo = _InMemoryNotesRepository();
      final foldersRepo = _InMemoryFoldersRepository();
      final tasksRepo = _InMemoryTasksRepository();

      final activeNote = Note(
        id: 'note-open-me',
        userId: 'user-a',
        title: 'Target Note Title',
        content: 'Target Note Content',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      final trashedNote = Note(
        id: 'note-trashed',
        userId: 'user-a',
        title: 'Trashed Note',
        content: 'Gone',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        isDeleted: true,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      notesRepo.seed(activeNote);
      notesRepo.seed(trashedNote);

      late NotesProvider notesProvider;
      late TasksProvider tasksProvider;
      late SettingsProvider settingsProvider;

      await tester.runAsync(() async {
        notesProvider = NotesProvider(
          notesRepository: notesRepo,
          foldersRepository: foldersRepo,
          scheduler: AndroidReminderScheduler(),
          noteIdStore: NoteNotificationIdStore(customDocumentsDir: tempDir),
        );
        tasksProvider = TasksProvider(
          engine: TaskEngine(
            repository: tasksRepo,
            scheduler: AndroidReminderScheduler(),
          ),
        );
        settingsProvider = SettingsProvider();

        await notesProvider.loadNotes();
        await tasksProvider.loadTasks();
      });

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsProvider>.value(value: settingsProvider),
            ChangeNotifierProvider<NotesProvider>.value(value: notesProvider),
            ChangeNotifierProvider<TasksProvider>.value(value: tasksProvider),
          ],
          child: const MaterialApp(
            home: HomeScreen(initialShowTasks: true),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      Future<void> pumpFrames() async {
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      // Safe fallback: trashed note does not open editor.
      NotificationActionHandler.handleForegroundResponse(
        NotificationResponse(
          notificationResponseType: NotificationResponseType.selectedNotification,
          id: 2100000101,
          payload: NotificationPayload.note(
            noteId: 'note-trashed',
            userId: 'user-a',
            notificationId: 2100000101,
          ).jsonEncodePayload(),
        ),
      );
      await pumpFrames();
      expect(find.byType(NoteEditorScreen), findsNothing);

      // Safe fallback: missing note does not open editor.
      NotificationActionHandler.handleForegroundResponse(
        NotificationResponse(
          notificationResponseType: NotificationResponseType.selectedNotification,
          id: 2100000102,
          payload: NotificationPayload.note(
            noteId: 'note-does-not-exist',
            userId: 'user-a',
            notificationId: 2100000102,
          ).jsonEncodePayload(),
        ),
      );
      await pumpFrames();
      expect(find.byType(NoteEditorScreen), findsNothing);

      // Safe fallback: other user's note is rejected.
      NotificationActionHandler.handleForegroundResponse(
        NotificationResponse(
          notificationResponseType: NotificationResponseType.selectedNotification,
          id: 2100000103,
          payload: NotificationPayload.note(
            noteId: 'note-open-me',
            userId: 'user-b',
            notificationId: 2100000103,
          ).jsonEncodePayload(),
        ),
      );
      await pumpFrames();
      expect(find.byType(NoteEditorScreen), findsNothing);

      // Valid active note switches to Notes tab and opens NoteEditorScreen.
      NotificationActionHandler.handleForegroundResponse(
        NotificationResponse(
          notificationResponseType: NotificationResponseType.selectedNotification,
          id: 2100000104,
          payload: NotificationPayload.note(
            noteId: 'note-open-me',
            userId: 'user-a',
            notificationId: 2100000104,
          ).jsonEncodePayload(),
        ),
      );
      await pumpFrames();
      expect(find.byType(NoteEditorScreen), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      notesProvider.dispose();
      tasksProvider.dispose();
      debugDefaultTargetPlatformOverride = null;
    });
  });
}
