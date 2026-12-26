import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';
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

  static const String taskMutationOperation = 'task_mutation';
  static const String noteMutationOperation = 'note_mutation';
  static final Object _restoreCallbackZoneKey = Object();

  static bool _isForegroundMutation(String? op) =>
      op == taskMutationOperation || op == noteMutationOperation;

  bool _isLocallyLocked = false;
  bool _inMemoryOnlyLock = false;
  int _taskMutationRefCount = 0;
  Object? _activeRestoreCallbackToken;
  String? _currentOperation;
  String? _lockedUserId;
  DateTime? _lockedAt;
  RandomAccessFile? _heldRaf;
  File? _customLockFile;
  ReceivePort? _heldPort;
  String? _heldPortName;
  Future<void>? _activeSerialOp;

  bool get isLocked => _isLocallyLocked || _heldRaf != null;
  bool get hasCustomLockFile => _customLockFile != null;
  bool get isInRestoreCompletionCallback =>
      _activeRestoreCallbackToken != null &&
      Zone.current[_restoreCallbackZoneKey] == _activeRestoreCallbackToken &&
      isLocked &&
      (_currentOperation == 'manual_restore' ||
          _currentOperation == 'first_run_restore');
  String? get currentOperation => _currentOperation;
  String? get lockedUserId => _lockedUserId;
  DateTime? get lockedAt => _lockedAt;

  Future<T> _enqueueSerial<T>(Future<T> Function() action) async {
    final prev = _activeSerialOp;
    final gate = Completer<void>();
    _activeSerialOp = gate.future;
    try {
      if (prev != null) {
        await prev;
      }
      return await action();
    } finally {
      if (identical(_activeSerialOp, gate.future)) {
        _activeSerialOp = null;
      }
      if (!gate.isCompleted) {
        gate.complete();
      }
    }
  }

  /// Runs [action] inside a Zone-scoped token while keeping the already-held
  /// restore lock active for same-isolate completion callbacks.
  Future<void> runWithRestoreCompletionCallback(
      Future<void> Function() action) async {
    final canAllow = isLocked &&
        (_currentOperation == 'manual_restore' ||
            _currentOperation == 'first_run_restore');
    if (!canAllow) {
      await action();
      return;
    }
    final token = Object();
    _activeRestoreCallbackToken = token;
    try {
      await runZoned(
        action,
        zoneValues: {_restoreCallbackZoneKey: token},
      );
    } finally {
      if (_activeRestoreCallbackToken == token) {
        _activeRestoreCallbackToken = null;
      }
    }
  }

  static String _isolateLockPortName(File targetFile) {
    final normalized = p.normalize(targetFile.absolute.path);
    final canonical = Platform.isWindows ? normalized.toLowerCase() : normalized;
    return 'quick_notes_backup_lock:$canonical';
  }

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
  Future<bool> isLockedGlobally({File? lockFile}) {
    return _enqueueSerial(() async {
      if (_isLocallyLocked || _heldRaf != null) return true;
      final targetFile = await resolveLockFile(lockFile: lockFile);
      final portName = _isolateLockPortName(targetFile);
      if (IsolateNameServer.lookupPortByName(portName) != null) {
        return true;
      }
      if (!targetFile.existsSync()) return false;

      // Claim same-PID port briefly before opening/closing targetFile so a
      // concurrent isolate in the same PID cannot race on POSIX fcntl locks.
      final probePort = ReceivePort();
      final claimed = IsolateNameServer.registerPortWithName(
        probePort.sendPort,
        portName,
      );
      if (!claimed) {
        probePort.close();
        return true;
      }
      try {
        final raf = targetFile.openSync(mode: FileMode.write);
        try {
          raf.lockSync(FileLock.exclusive);
          raf.unlockSync();
          raf.closeSync();
          return false;
        } catch (_) {
          try {
            raf.closeSync();
          } catch (_) {}
          return true;
        }
      } catch (_) {
        return true;
      } finally {
        IsolateNameServer.removePortNameMapping(portName);
        probePort.close();
      }
    });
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
    bool skipFileLockInTest = false,
    bool allowInMemoryFallbackInTest = false,
  }) {
    return _enqueueSerial(() async {
      final now = DateTime.now().toUtc();

      // 1. Check in-memory state in the current isolate
      if (_isLocallyLocked || _heldRaf != null) {
        if (_isForegroundMutation(operation) &&
            _isForegroundMutation(_currentOperation)) {
          _taskMutationRefCount++;
          return true;
        }
        return false;
      }

      if (skipFileLockInTest) {
        _inMemoryOnlyLock = true;
        _isLocallyLocked = true;
        _currentOperation = operation;
        _lockedUserId = userId;
        _lockedAt = now;
        _taskMutationRefCount = _isForegroundMutation(operation) ? 1 : 0;
        return true;
      }

      // 2. Atomically claim same-PID cross-isolate port BEFORE touching targetFile.
      // On POSIX, opening/closing another fd to the same inode drops fcntl locks
      // for the entire PID, so losing isolates must never open targetFile.
      final File targetFile;
      try {
        targetFile = await resolveLockFile(lockFile: lockFile);
      } catch (e) {
        if (allowInMemoryFallbackInTest) {
          _inMemoryOnlyLock = true;
          _isLocallyLocked = true;
          _currentOperation = operation;
          _lockedUserId = userId;
          _lockedAt = now;
          _taskMutationRefCount = _isForegroundMutation(operation) ? 1 : 0;
          return true;
        }
        rethrow;
      }

      final portName = _isolateLockPortName(targetFile);
      final port = ReceivePort();
      final registered = IsolateNameServer.registerPortWithName(
        port.sendPort,
        portName,
      );
      if (!registered) {
        port.close();
        return false;
      }

      RandomAccessFile? raf;
      try {
        if (!targetFile.existsSync()) {
          targetFile.createSync(recursive: true);
        }
        raf = await targetFile.open(mode: FileMode.write);
        await raf.lock(FileLock.exclusive);
      } catch (_) {
        // Kernel file lock is already held by another process (or open failed).
        // We uniquely own `portName` in this PID, so closing raf only cleans up
        // our own failed attempt.
        try {
          await raf?.close();
        } catch (_) {}
        IsolateNameServer.removePortNameMapping(portName);
        port.close();
        return false;
      }

      // 3. Cross-isolate port + OS file lock successfully acquired: record state
      _inMemoryOnlyLock = false;
      _heldRaf = raf;
      _heldPort = port;
      _heldPortName = portName;
      _isLocallyLocked = true;
      _currentOperation = operation;
      _lockedUserId = userId;
      _lockedAt = now;
      _taskMutationRefCount = _isForegroundMutation(operation) ? 1 : 0;

      // 4. Record metadata in SharedPreferences for observability
      try {
        final sp = prefs ?? await SharedPreferences.getInstance();
        await sp.reload();
        final lockData = jsonEncode({
          'operation': operation,
          'userId': userId,
          'lockedAt': now.toIso8601String(),
          'expiresAt': now.add(timeout).toIso8601String(),
        });
        await sp.setString(keyLockState, lockData);
      } catch (_) {}

      return true;
    });
  }

  /// Releases the currently held lock (no-op if this isolate is not the owner).
  Future<void> release({SharedPreferences? prefs}) {
    return _enqueueSerial(() async {
      final ownsLock = _isLocallyLocked ||
          _heldRaf != null ||
          _heldPortName != null ||
          _heldPort != null;
      if (!ownsLock) {
        return;
      }

      if (_isForegroundMutation(_currentOperation) &&
          _taskMutationRefCount > 1) {
        _taskMutationRefCount--;
        return;
      }

      final wasInMemoryOnly = _inMemoryOnlyLock;
      _inMemoryOnlyLock = false;
      _taskMutationRefCount = 0;
      _isLocallyLocked = false;
      _activeRestoreCallbackToken = null;
      _currentOperation = null;
      _lockedUserId = null;
      _lockedAt = null;

      if (_heldPortName != null) {
        IsolateNameServer.removePortNameMapping(_heldPortName!);
        _heldPortName = null;
      }
      _heldPort?.close();
      _heldPort = null;

      if (_heldRaf != null) {
        try {
          await _heldRaf!.unlock();
          await _heldRaf!.close();
        } catch (_) {}
        _heldRaf = null;
      }

      if (!wasInMemoryOnly) {
        try {
          final sp = prefs ?? await SharedPreferences.getInstance();
          await sp.remove(keyLockState);
        } catch (_) {}
      }
    });
  }

  /// Resets local in-memory lock state and releases any held file handles (useful for test isolation).
  void resetLocalState() {
    if (_heldPortName != null) {
      IsolateNameServer.removePortNameMapping(_heldPortName!);
      _heldPortName = null;
    }
    _heldPort?.close();
    _heldPort = null;

    if (_heldRaf != null) {
      try {
        _heldRaf!.unlockSync();
        _heldRaf!.closeSync();
      } catch (_) {}
      _heldRaf = null;
    }
    _inMemoryOnlyLock = false;
    _taskMutationRefCount = 0;
    _isLocallyLocked = false;
    _activeRestoreCallbackToken = null;
    _currentOperation = null;
    _lockedUserId = null;
    _lockedAt = null;
  }
}
