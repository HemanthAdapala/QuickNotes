import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// BackupOperationLock — Centralized lock preventing concurrent backup and restore executions.
///
/// Ensures mutual exclusion between:
/// - Automated background backups
/// - Manual user-initiated backups
/// - Restore operations
/// - Multiple background triggers across isolates or processes
///
/// Features:
/// 1. In-memory lock for zero-latency in-isolate checks.
/// 2. Kernel-level OS file locking ([RandomAccessFile.lock(FileLock.exclusive)])
///    guaranteeing atomic cross-isolate and cross-process mutual exclusion.
/// 3. Crash resilience: If an isolate or process crashes mid-operation, the OS kernel
///    automatically closes the file descriptor and releases the lock immediately,
///    eliminating deadlocks without prematurely stealing active locks.
/// 4. Persistent [SharedPreferences] metadata for observability.
class BackupOperationLock {
  static final BackupOperationLock _instance = BackupOperationLock._internal();
  factory BackupOperationLock() => _instance;
  BackupOperationLock._internal();

  static const String keyLockState = 'backup_operation_lock_state';
  static const String defaultLockFileName = 'quick_notes_backup_operation.lock';

  bool _isLocallyLocked = false;
  String? _currentOperation;
  String? _lockedUserId;
  DateTime? _lockedAt;
  RandomAccessFile? _heldRaf;
  File? _customLockFile;

  bool get isLocked => _isLocallyLocked || _heldRaf != null;
  String? get currentOperation => _currentOperation;
  String? get lockedUserId => _lockedUserId;
  DateTime? get lockedAt => _lockedAt;

  /// Resolves the canonical lock file in the application's persistent sandbox.
  ///
  /// Priority:
  /// 1. Explicit [lockFile] argument if provided (for testing or caller overrides).
  /// 2. Custom lock file configured via [setCustomLockFile].
  /// 3. Application persistent documents directory: `<docsDir>/quick_notes_backup_operation.lock`.
  ///
  /// Ensures foreground Flutter isolates and background WorkManager isolates resolve
  /// the identical physical lock file on disk.
  Future<File> resolveLockFile({File? lockFile}) async {
    if (lockFile != null) return lockFile;
    if (_customLockFile != null) return _customLockFile!;
    final docsDir = await getApplicationDocumentsDirectory();
    if (!docsDir.existsSync()) {
      docsDir.createSync(recursive: true);
    }
    return File(p.join(docsDir.path, defaultLockFileName));
  }

  /// Configures a custom lock file path (useful for testing or isolated environments).
  void setCustomLockFile(File? file) {
    _customLockFile = file;
  }

  /// Checks whether the lock is currently held by any isolate or process.
  Future<bool> isLockedGlobally({File? lockFile}) async {
    if (_isLocallyLocked || _heldRaf != null) return true;
    final targetFile = await resolveLockFile(lockFile: lockFile);
    if (!targetFile.existsSync()) return false;
    try {
      final raf = await targetFile.open(mode: FileMode.write);
      try {
        await raf.lock(FileLock.exclusive);
        await raf.unlock();
        await raf.close();
        return false;
      } catch (_) {
        await raf.close();
        return true;
      }
    } catch (_) {
      return true;
    }
  }

  /// Attempts to acquire the lock for [operation] and [userId].
  ///
  /// Returns `true` if acquired, `false` if an active lock is held by this or another isolate/process.
  Future<bool> acquire({
    required String operation,
    required String userId,
    Duration timeout = const Duration(minutes: 5),
    SharedPreferences? prefs,
    File? lockFile,
  }) async {
    final now = DateTime.now().toUtc();

    // 1. Check in-memory state in the current isolate
    if (_isLocallyLocked && _heldRaf != null) {
      return false;
    }

    // 2. Attempt atomic kernel-level file lock (cross-isolate & cross-process mutex)
    final targetFile = await resolveLockFile(lockFile: lockFile);
    RandomAccessFile raf;
    try {
      if (!targetFile.existsSync()) {
        targetFile.createSync(recursive: true);
      }
      raf = await targetFile.open(mode: FileMode.write);
      await raf.lock(FileLock.exclusive);
    } catch (_) {
      // Kernel file lock is already held by an actively running operation
      return false;
    }

    // 3. File lock successfully acquired: record state
    _heldRaf = raf;
    _isLocallyLocked = true;
    _currentOperation = operation;
    _lockedUserId = userId;
    _lockedAt = now;

    // 4. Record metadata in SharedPreferences for observability
    try {
      final sp = prefs ?? await SharedPreferences.getInstance();
      final lockData = jsonEncode({
        'operation': operation,
        'userId': userId,
        'lockedAt': now.toIso8601String(),
        'expiresAt': now.add(timeout).toIso8601String(),
      });
      await sp.setString(keyLockState, lockData);
    } catch (_) {}

    return true;
  }

  /// Releases the currently held lock.
  Future<void> release({SharedPreferences? prefs}) async {
    _isLocallyLocked = false;
    _currentOperation = null;
    _lockedUserId = null;
    _lockedAt = null;

    if (_heldRaf != null) {
      try {
        await _heldRaf!.unlock();
        await _heldRaf!.close();
      } catch (_) {}
      _heldRaf = null;
    }

    try {
      final sp = prefs ?? await SharedPreferences.getInstance();
      await sp.remove(keyLockState);
    } catch (_) {}
  }

  /// Resets local in-memory lock state and releases any held file handles (useful for test isolation).
  void resetLocalState() {
    if (_heldRaf != null) {
      try {
        _heldRaf!.unlockSync();
        _heldRaf!.closeSync();
      } catch (_) {}
      _heldRaf = null;
    }
    _isLocallyLocked = false;
    _currentOperation = null;
    _lockedUserId = null;
    _lockedAt = null;
  }
}
