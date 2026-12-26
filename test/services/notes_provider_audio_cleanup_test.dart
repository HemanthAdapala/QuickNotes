import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/providers/notes_provider.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/services/backup/attachment_uri_resolver.dart';
import 'package:quick_notes/services/note_notification_id_store.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _InMemoryNotesRepository implements NotesRepository {
  final List<Note> notes = [];
  bool throwOnGetNotes = false;

  @override
  Future<List<Note>> getNotes() async {
    if (throwOnGetNotes) {
      throw StateError('Simulated reference inspection failure');
    }
    return notes.where((n) => !n.isDeleted).toList();
  }

  @override
  Future<List<Note>> getTrashNotes() async {
    return notes.where((n) => n.isDeleted).toList();
  }

  @override
  Future<Note?> getNoteById(String id) async {
    for (final n in notes) {
      if (n.id == id) return n;
    }
    return null;
  }

  @override
  Future<int> deleteNote(String id) async {
    final before = notes.length;
    notes.removeWhere((n) => n.id == id);
    return before - notes.length;
  }

  @override
  Future<int> emptyTrash() async {
    final before = notes.length;
    notes.removeWhere((n) => n.isDeleted);
    return before - notes.length;
  }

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
  Future<List<Note>> searchNotes(String query) async => [];

  @override
  Future<int> insertNote(Note note) async {
    notes.add(note);
    return 1;
  }

  @override
  Future<int> updateNote(Note note) async => 1;

  @override
  Future<int> togglePin(String id) async => 1;

  @override
  Future<int> toggleFavorite(String id) async => 1;

  @override
  Future<int> toggleArchive(String id) async => 1;

  @override
  Future<int> trashNote(String id) async => 1;

  @override
  Future<int> restoreNote(String id) async => 1;
}

class _NoopFoldersRepository implements FoldersRepository {
  @override
  Future<int> deleteFolder(String id) async => 0;

  @override
  Future<List<Folder>> getFolders() async => [];

  @override
  Future<List<Folder>> getTrashFolders() async => [];

  @override
  Future<int> insertFolder(Folder folder) async => 0;

  @override
  Future<int> restoreFolder(String id) async => 0;

  @override
  Future<int> trashFolder(String id) async => 0;

  @override
  Future<int> updateFolder(Folder folder) async => 0;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late Directory docsDir;
  late Directory audioDir;
  late _InMemoryNotesRepository repo;
  late NotesProvider provider;

  setUp(() async {
    tempRoot = Directory.systemTemp.createTempSync('qn_provider_audio_2c3_');
    docsDir = Directory(p.join(tempRoot.path, 'docs'))..createSync();
    audioDir = Directory(p.join(docsDir.path, 'audio'))..createSync();

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async {
        switch (call.method) {
          case 'getApplicationDocumentsDirectory':
          case 'getTemporaryDirectory':
            return docsDir.path;
          default:
            return null;
        }
      },
    );

    SharedPreferences.setMockInitialValues({});
    SessionManager().resetForTesting();
    await SessionManager().saveSession(
      userId: 'usr_provider_2c3',
      sessionType: SessionType.offline,
    );
    await SessionManager().setOnboardingCompleted();
    AttachmentUriResolver.resetCacheForTest();
    AttachmentUriResolver.setCustomDocumentsDir(docsDir.path);

    repo = _InMemoryNotesRepository();
    provider = NotesProvider(
      notesRepository: repo,
      foldersRepository: _NoopFoldersRepository(),
      noteIdStore: NoteNotificationIdStore(customDocumentsDir: docsDir),
    );
    // Allow initial async load triggered by constructor to settle.
    await Future<void>.delayed(Duration.zero);
  });

  tearDown(() async {
    provider.dispose();
    AttachmentUriResolver.resetCacheForTest();
    SessionManager().resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  Note makeNote({
    required String id,
    required List<Map<String, dynamic>> attachments,
    bool isDeleted = false,
  }) {
    final now = DateTime.now().toUtc();
    return Note(
      id: id,
      userId: 'usr_provider_2c3',
      title: 'Note $id',
      content: 'Body $id',
      tags: const [],
      colorValue: 0xFFFFFFFF,
      attachments: attachments,
      isDeleted: isDeleted,
      createdAt: now,
      updatedAt: now,
    );
  }

  group('Phase 2C.3A — NotesProvider Safe Audio Deletion', () {
    test('single-note delete removes unreferenced audio', () async {
      final audioX = File(p.join(audioDir.path, 'single_x.m4a'))
        ..writeAsBytesSync([1, 2, 3, 4], flush: true);
      repo.notes.add(makeNote(
        id: 'note_a',
        attachments: [
          {'type': 'voice', 'path': audioX.path, 'duration': 2},
        ],
      ));

      await provider.deleteNote('note_a');

      expect(repo.notes, isEmpty);
      expect(audioX.existsSync(), isFalse);
    });

    test('shared audio is preserved when deleting A, removed when deleting B',
        () async {
      final sharedX = File(p.join(audioDir.path, 'shared_x.m4a'))
        ..writeAsBytesSync([10, 20, 30], flush: true);
      repo.notes.addAll([
        makeNote(
          id: 'note_a',
          attachments: [
            {'type': 'voice', 'path': sharedX.path, 'duration': 5},
          ],
        ),
        makeNote(
          id: 'note_b',
          attachments: [
            {'type': 'voice', 'path': sharedX.path, 'duration': 5},
          ],
        ),
      ]);

      await provider.deleteNote('note_a');
      expect(repo.notes.map((n) => n.id), equals(['note_b']));
      expect(sharedX.existsSync(), isTrue);

      await provider.deleteNote('note_b');
      expect(repo.notes, isEmpty);
      expect(sharedX.existsSync(), isFalse);
    });

    test('emptyTrash deletes unreferenced audio and preserves audio shared with active note',
        () async {
      final unrefTrash = File(p.join(audioDir.path, 'unref_trash.m4a'))
        ..writeAsBytesSync([7, 8, 9], flush: true);
      final sharedActive = File(p.join(audioDir.path, 'shared_active.m4a'))
        ..writeAsBytesSync([4, 5, 6], flush: true);

      repo.notes.addAll([
        makeNote(
          id: 'active_1',
          isDeleted: false,
          attachments: [
            {'type': 'voice', 'path': sharedActive.path, 'duration': 3},
          ],
        ),
        makeNote(
          id: 'trash_1',
          isDeleted: true,
          attachments: [
            {'type': 'voice', 'path': unrefTrash.path, 'duration': 2},
            {'type': 'voice', 'path': sharedActive.path, 'duration': 3},
          ],
        ),
      ]);

      await provider.emptyTrash();

      expect(repo.notes.map((n) => n.id), equals(['active_1']));
      expect(unrefTrash.existsSync(), isFalse);
      expect(sharedActive.existsSync(), isTrue);
    });

    test('reference inspection failure skips audio cleanup and preserves existing files',
        () async {
      final protectedFile = File(p.join(audioDir.path, 'keep_on_error.m4a'))
        ..writeAsBytesSync([11, 22, 33, 44], flush: true);
      repo.notes.add(makeNote(
        id: 'note_err',
        attachments: [
          {'type': 'voice', 'path': protectedFile.path, 'duration': 4},
        ],
      ));

      repo.throwOnGetNotes = true;
      await provider.deleteNote('note_err');

      // SQLite delete still completed, and audio cleanup was safely skipped.
      expect(repo.notes, isEmpty);
      expect(protectedFile.existsSync(), isTrue);
      expect(protectedFile.readAsBytesSync(), equals([11, 22, 33, 44]));
    });
  });
}
