import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:quick_notes/services/backup/backup_operation_lock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SharedPreferences prefs;
  late BackupOperationLock lock;
  late Directory tempTestDir;
  late File lockFile;
  late Directory mockDocsDir;

  setUpAll(() {
    mockDocsDir = Directory(p.join(Directory.current.path, '.test_mock_docs_lock'));
    if (!mockDocsDir.existsSync()) {
      mockDocsDir.createSync(recursive: true);
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async {
        return mockDocsDir.path;
      },
    );
  });

  tearDownAll(() {
    try {
      if (mockDocsDir.existsSync()) {
        mockDocsDir.deleteSync(recursive: true);
      }
    } catch (_) {}
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();

    tempTestDir = Directory.systemTemp.createTempSync('lock_test_');
    lockFile = File(p.join(tempTestDir.path, 'test_backup.lock'));

    lock = BackupOperationLock();
    lock.resetLocalState();
    lock.setCustomLockFile(lockFile);
  });

  tearDown(() async {
    await lock.release(prefs: prefs);
    lock.resetLocalState();
    lock.setCustomLockFile(null);
    try {
      if (tempTestDir.existsSync()) {
        tempTestDir.deleteSync(recursive: true);
      }
    } catch (_) {}
  });

  group('BackupOperationLock Concurrency Tests (Criteria 22–24)', () {
    const userA = 'user_alice';
    const userB = 'user_bob';

    test('22. Simultaneous triggers cannot overlap (mutual exclusion)', () async {
      // 1. First operation acquires lock
      final acquired1 = await lock.acquire(
        operation: 'auto_backup',
        userId: userA,
        prefs: prefs,
        lockFile: lockFile,
      );
      expect(acquired1, isTrue);
      expect(lock.isLocked, isTrue);

      // 2. Second concurrent operation attempts acquisition
      final acquired2 = await lock.acquire(
        operation: 'manual_backup',
        userId: userB,
        prefs: prefs,
        lockFile: lockFile,
      );
      expect(acquired2, isFalse, reason: 'Concurrent acquisition must be rejected');

      // 3. First operation releases
      await lock.release(prefs: prefs);
      expect(lock.isLocked, isFalse);

      // 4. Now second operation can acquire
      final acquired3 = await lock.acquire(
        operation: 'manual_backup',
        userId: userB,
        prefs: prefs,
        lockFile: lockFile,
      );
      expect(acquired3, isTrue);
    });

    test('23. A long-running backup cannot be stolen by another operation even if timeout passes', () async {
      // First operation acquires with a very short 1-millisecond timeout
      final acquired1 = await lock.acquire(
        operation: 'long_running_backup',
        userId: userA,
        timeout: const Duration(milliseconds: 1),
        prefs: prefs,
        lockFile: lockFile,
      );
      expect(acquired1, isTrue);

      // Wait 50ms so the timeout duration has passed in wall-clock time
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Attempt to steal lock from another operation while the first is still running
      // Because the OS kernel file lock is still actively held by raf1, acquisition MUST fail!
      final lock2 = BackupOperationLock();
      final stolen = await lock2.acquire(
        operation: 'interloper_backup',
        userId: userB,
        prefs: prefs,
        lockFile: lockFile,
      );

      expect(stolen, isFalse,
          reason: 'Active operation holding OS lock descriptor can NEVER be stolen, preventing overlap!');
    });

    test('24. Releasing the lock clears both OS file lock and SharedPreferences metadata', () async {
      await lock.acquire(
        operation: 'auto_backup',
        userId: userA,
        prefs: prefs,
        lockFile: lockFile,
      );

      expect(prefs.containsKey(BackupOperationLock.keyLockState), isTrue);
      expect(lock.isLocked, isTrue);

      await lock.release(prefs: prefs);

      expect(prefs.containsKey(BackupOperationLock.keyLockState), isFalse);
      expect(lock.isLocked, isFalse);
      expect(await lock.isLockedGlobally(lockFile: lockFile), isFalse);
    });

    test('25. resetLocalState releases handles without crashing', () {
      expect(() {
        lock.resetLocalState();
      }, returnsNormally);
      expect(lock.isLocked, isFalse);
    });

    test('26. Default lock path resolves to application documents directory and not system temp', () async {
      lock.setCustomLockFile(null);
      final defaultFile = await lock.resolveLockFile();

      expect(defaultFile.path, equals(p.join(mockDocsDir.path, BackupOperationLock.defaultLockFileName)));
      expect(defaultFile.path.startsWith(mockDocsDir.path), isTrue);
      expect(defaultFile.path.contains(Directory.systemTemp.path), isFalse);
    });

    test('27. Lock path resolution is deterministic across repeated calls and separate instances', () async {
      lock.setCustomLockFile(null);
      final file1 = await lock.resolveLockFile();
      final file2 = await lock.resolveLockFile();
      final file3 = await BackupOperationLock().resolveLockFile();

      expect(file1.path, equals(file2.path));
      expect(file2.path, equals(file3.path));
    });

    test('28. Acquire and release succeed on default application documents lock path', () async {
      lock.setCustomLockFile(null);
      final acquired = await lock.acquire(
        operation: 'default_path_test',
        userId: userA,
        prefs: prefs,
      );
      expect(acquired, isTrue);
      expect(lock.isLocked, isTrue);

      await lock.release(prefs: prefs);
      expect(lock.isLocked, isFalse);
    });
  });
}

