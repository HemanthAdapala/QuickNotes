import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/database_exceptions.dart';
import 'package:quick_notes/models/database_integrity_result.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/task_item.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const uuid = Uuid();

  setUpAll(() {
    // Mock path_provider platform channel for desktop/CLI unit test environment
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async {
        return '.';
      },
    );

    // Initialize FFI for local SQLite testing
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('DatabaseService Phase 1.1 — Database Safety Foundation Tests', () {
    final dbService = DatabaseService.instance;

    test('1. Successful transaction commits writes atomically', () async {
      final id1 = 'test_tx_${uuid.v4()}';
      final id2 = 'test_tx_${uuid.v4()}';

      final note1 = Note(
        id: id1,
        title: 'Transaction Note 1',
        content: 'Content 1',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

      final note2 = Note(
        id: id2,
        title: 'Transaction Note 2',
        content: 'Content 2',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

      await dbService.runInTransaction((executor) async {
        await executor.insert('notes', note1.toMap());
        await executor.insert('notes', note2.toMap());
      });

      final fetched1 = await dbService.queryById(id1);
      final fetched2 = await dbService.queryById(id2);

      expect(fetched1, isNotNull);
      expect(fetched1!.title, equals('Transaction Note 1'));
      expect(fetched2, isNotNull);
      expect(fetched2!.title, equals('Transaction Note 2'));
    });

    test('2. Failed transaction rolls back all writes executed within the block', () async {
      final rollbackId = 'test_rollback_${uuid.v4()}';

      final noteOk = Note(
        id: rollbackId,
        title: 'Rollback Note OK',
        content: 'Content OK',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

      expect(
        () async {
          await dbService.runInTransaction((executor) async {
            await executor.insert('notes', noteOk.toMap());
            // Intentionally throw exception midway through transaction
            throw Exception('Simulated atomic write failure');
          });
        },
        throwsA(isA<DatabaseTransactionException>()),
      );

      // Verify that noteOk was rolled back and is NOT present in database
      final fetched = await dbService.queryById(rollbackId);
      expect(fetched, isNull);
    });

    test('3. Nested transaction calls execute safely without throwing TransactionAlreadyStarted', () async {
      final outerId = 'test_nested_outer_${uuid.v4()}';
      final innerId = 'test_nested_inner_${uuid.v4()}';

      final noteOuter = Note(
        id: outerId,
        title: 'Outer Note',
        content: 'Outer Content',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

      final noteInner = Note(
        id: innerId,
        title: 'Inner Note',
        content: 'Inner Content',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

      await dbService.runInTransaction((outerExecutor) async {
        await outerExecutor.insert('notes', noteOuter.toMap());

        // Nested call to runInTransaction
        await dbService.runInTransaction((innerExecutor) async {
          await innerExecutor.insert('notes', noteInner.toMap());
        });
      });

      final fetchedOuter = await dbService.queryById(outerId);
      final fetchedInner = await dbService.queryById(innerId);

      expect(fetchedOuter, isNotNull);
      expect(fetchedInner, isNotNull);
    });

    test('4. Database exception propagates cleanly wrapped in DatabaseTransactionException', () async {
      expect(
        () async {
          await dbService.runInTransaction((executor) async {
            // Intentionally run invalid SQL syntax to trigger SQLite exception
            await executor.execute('INVALID SQL SYNTAX HERE');
          });
        },
        throwsA(isA<DatabaseTransactionException>()),
      );
    });

    test('5. Database integrity check reports healthy database', () async {
      final DatabaseIntegrityResult result = await dbService.checkIntegrity();

      expect(result.isHealthy, isTrue);
      expect(result.errors, isEmpty);
    });

    test('6. Transaction executes purely locally with zero network dependency', () async {
      final fastId = 'test_fast_${uuid.v4()}';
      final stopwatch = Stopwatch()..start();

      final noteFast = Note(
        id: fastId,
        title: 'Fast Local Note',
        content: 'Fast Local Content',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

      await dbService.runInTransaction((executor) async {
        await executor.insert('notes', noteFast.toMap());
      });

      stopwatch.stop();

      // Verify transaction execution finished sub-500ms locally
      expect(stopwatch.elapsedMilliseconds, lessThan(500));
      final fetched = await dbService.queryById(fastId);
      expect(fetched, isNotNull);
    });
  });

  group('DatabaseService — Atomic Backup Snapshot Tests (Phase 2 Step 1)', () {
    final dbService = DatabaseService.instance;

    test('1. Rejects empty or whitespace userId with ArgumentError', () async {
      expect(() => dbService.getBackupSnapshot(''), throwsA(isA<ArgumentError>()));
      expect(() => dbService.getBackupSnapshot('   '), throwsA(isA<ArgumentError>()));
    });

    test('2. Atomically reads folders, notes, and tasks with strict user isolation', () async {
      final userA = 'user_snapshot_a_${uuid.v4()}';
      final userB = 'user_snapshot_b_${uuid.v4()}';

      final folderA = Folder(
        id: 'f_a_${uuid.v4()}',
        userId: userA,
        name: 'Alpha Folder',
        createdAt: DateTime.now(),
      );
      final noteA = Note(
        id: 'n_a_${uuid.v4()}',
        userId: userA,
        title: 'Alpha Note',
        content: 'Alpha Content',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      final taskA = TaskItem(
        id: 't_a_${uuid.v4()}',
        userId: userA,
        title: 'Alpha Task',
        dueDate: DateTime.now().add(const Duration(days: 1)),
        priority: 'High',
      );

      final folderB = Folder(
        id: 'f_b_${uuid.v4()}',
        userId: userB,
        name: 'Beta Folder',
        createdAt: DateTime.now(),
      );
      final noteB = Note(
        id: 'n_b_${uuid.v4()}',
        userId: userB,
        title: 'Beta Note',
        content: 'Beta Content',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      final taskB = TaskItem(
        id: 't_b_${uuid.v4()}',
        userId: userB,
        title: 'Beta Task',
        dueDate: DateTime.now().add(const Duration(days: 2)),
        priority: 'Low',
      );

      final db = await dbService.database;
      await db.insert('folders', folderA.toMap());
      await db.insert('notes', noteA.toMap());
      await db.insert('tasks', taskA.toMap());

      await db.insert('folders', folderB.toMap());
      await db.insert('notes', noteB.toMap());
      await db.insert('tasks', taskB.toMap());

      final snapshotA = await dbService.getBackupSnapshot(userA);

      expect(snapshotA.folders.length, equals(1));
      expect(snapshotA.folders.first.id, equals(folderA.id));
      expect(snapshotA.folders.first.userId, equals(userA));

      expect(snapshotA.notes.length, equals(1));
      expect(snapshotA.notes.first.id, equals(noteA.id));
      expect(snapshotA.notes.first.userId, equals(userA));

      expect(snapshotA.tasks.length, equals(1));
      expect(snapshotA.tasks.first.id, equals(taskA.id));
      expect(snapshotA.tasks.first.userId, equals(userA));
    });

    test('3. Preserves active vs trash classification and concatenation ordering', () async {
      final user = 'user_trash_${uuid.v4()}';

      final activeFolder = Folder(
        id: 'f_act_${uuid.v4()}',
        userId: user,
        name: 'Active Folder',
        isDeleted: false,
        createdAt: DateTime.now(),
      );
      final trashFolder = Folder(
        id: 'f_trsh_${uuid.v4()}',
        userId: user,
        name: 'Trash Folder',
        isDeleted: true,
        deletedAt: DateTime.now(),
        createdAt: DateTime.now(),
      );

      final activeNote = Note(
        id: 'n_act_${uuid.v4()}',
        userId: user,
        title: 'Active Note',
        content: 'Content',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        isDeleted: false,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      final trashNote = Note(
        id: 'n_trsh_${uuid.v4()}',
        userId: user,
        title: 'Trash Note',
        content: 'Content',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        isDeleted: true,
        deletedAt: DateTime.now(),
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

      final activeTask = TaskItem(
        id: 't_act_${uuid.v4()}',
        userId: user,
        title: 'Active Task',
        dueDate: DateTime.now(),
        priority: 'Medium',
        isDeleted: false,
      );
      final trashTask = TaskItem(
        id: 't_trsh_${uuid.v4()}',
        userId: user,
        title: 'Trash Task',
        dueDate: DateTime.now(),
        priority: 'Medium',
        isDeleted: true,
        deletedAt: DateTime.now(),
      );

      final db = await dbService.database;
      await db.insert('folders', activeFolder.toMap());
      await db.insert('folders', trashFolder.toMap());
      await db.insert('notes', activeNote.toMap());
      await db.insert('notes', trashNote.toMap());
      await db.insert('tasks', activeTask.toMap());
      await db.insert('tasks', trashTask.toMap());

      final snapshot = await dbService.getBackupSnapshot(user);

      // Verify folder classification
      expect(snapshot.activeFolders.map((f) => f.id), contains(activeFolder.id));
      expect(snapshot.activeFolders.map((f) => f.id), isNot(contains(trashFolder.id)));
      expect(snapshot.trashFolders.map((f) => f.id), contains(trashFolder.id));
      expect(snapshot.trashFolders.map((f) => f.id), isNot(contains(activeFolder.id)));
      expect(snapshot.allFolders.length, equals(2));
      expect(snapshot.allFolders.first.id, equals(activeFolder.id));
      expect(snapshot.allFolders.last.id, equals(trashFolder.id));

      // Verify note classification
      expect(snapshot.activeNotes.map((n) => n.id), contains(activeNote.id));
      expect(snapshot.activeNotes.map((n) => n.id), isNot(contains(trashNote.id)));
      expect(snapshot.trashNotes.map((n) => n.id), contains(trashNote.id));
      expect(snapshot.trashNotes.map((n) => n.id), isNot(contains(activeNote.id)));
      expect(snapshot.allNotes.length, equals(2));
      expect(snapshot.allNotes.first.id, equals(activeNote.id));
      expect(snapshot.allNotes.last.id, equals(trashNote.id));

      // Verify task classification
      expect(snapshot.activeTasks.map((t) => t.id), contains(activeTask.id));
      expect(snapshot.activeTasks.map((t) => t.id), isNot(contains(trashTask.id)));
      expect(snapshot.trashTasks.map((t) => t.id), contains(trashTask.id));
      expect(snapshot.trashTasks.map((t) => t.id), isNot(contains(activeTask.id)));
      expect(snapshot.allTasks.length, equals(2));
      expect(snapshot.allTasks.first.id, equals(activeTask.id));
      expect(snapshot.allTasks.last.id, equals(trashTask.id));
    });

    test('4. Preserves query ordering: folders (name ASC), notes (pinned DESC, updated DESC), tasks (dueDate DESC)', () async {
      final user = 'user_order_${uuid.v4()}';
      final now = DateTime.now();

      final folderZ = Folder(id: 'f_z_${uuid.v4()}', userId: user, name: 'Zebra', createdAt: now);
      final folderA = Folder(id: 'f_a_${uuid.v4()}', userId: user, name: 'Apple', createdAt: now);

      final unpinnedNote = Note(
        id: 'n_unpinned_${uuid.v4()}',
        userId: user,
        title: 'Recent Unpinned',
        content: '',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        isPinned: false,
        createdAt: now,
        updatedAt: now.add(const Duration(minutes: 10)),
      );
      final pinnedOldNote = Note(
        id: 'n_pinned_${uuid.v4()}',
        userId: user,
        title: 'Old Pinned',
        content: '',
        tags: const [],
        attachments: const [],
        colorValue: 0,
        isPinned: true,
        createdAt: now,
        updatedAt: now,
      );

      final taskLater = TaskItem(
        id: 't_later_${uuid.v4()}',
        userId: user,
        title: 'Later Task',
        dueDate: now.add(const Duration(days: 5)),
        priority: 'High',
      );
      final taskEarlier = TaskItem(
        id: 't_earlier_${uuid.v4()}',
        userId: user,
        title: 'Earlier Task',
        dueDate: now.add(const Duration(days: 1)),
        priority: 'High',
      );

      final db = await dbService.database;
      await db.insert('folders', folderZ.toMap());
      await db.insert('folders', folderA.toMap());
      await db.insert('notes', unpinnedNote.toMap());
      await db.insert('notes', pinnedOldNote.toMap());
      await db.insert('tasks', taskEarlier.toMap());
      await db.insert('tasks', taskLater.toMap());

      final snapshot = await dbService.getBackupSnapshot(user);

      // Folders ordered by name ASC: Apple, then Zebra
      expect(snapshot.folders[0].name, equals('Apple'));
      expect(snapshot.folders[1].name, equals('Zebra'));

      // Notes ordered by isPinned DESC, updatedAt DESC: Pinned note first
      expect(snapshot.notes[0].id, equals(pinnedOldNote.id));
      expect(snapshot.notes[1].id, equals(unpinnedNote.id));

      // Tasks ordered by dueDate DESC: Later task first
      expect(snapshot.tasks[0].id, equals(taskLater.id));
      expect(snapshot.tasks[1].id, equals(taskEarlier.id));
    });
  });
}
