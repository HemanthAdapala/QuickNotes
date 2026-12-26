import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Persistent, collision-safe notification ID allocator for note reminders.
///
/// Allocates integer IDs strictly within [minNoteId, maxNoteId]
/// (`2,100,000,001` .. `2,147,483,647`), completely disjoint from task base IDs
/// (`1` .. `700,000,000`) and task horizon IDs (`700,000,001` .. `2,100,000,000`).
class NoteNotificationIdStore {
  static const int minNoteId = 2100000001;
  static const int maxNoteId = 2147483647;
  static const int slotCount = maxNoteId - minNoteId + 1;

  final Directory? customDocumentsDir;

  NoteNotificationIdStore({this.customDocumentsDir});

  static String sanitizeUserId(String userId) {
    if (userId.isEmpty) return 'unknown_user';
    return userId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
  }

  /// Computes the deterministic seed ID in [minNoteId, maxNoteId] from
  /// `SHA-256('note:<userId>:<noteId>')`.
  static int computeDeterministicSeed({
    required String userId,
    required String noteId,
  }) {
    final digest = sha256.convert(utf8.encode('note:$userId:$noteId')).bytes;
    final unsigned32 = (digest[0] << 24) |
        (digest[1] << 16) |
        (digest[2] << 8) |
        digest[3];
    return minNoteId + (unsigned32 % slotCount);
  }

  Future<File> _storeFileForUser(String userId) async {
    final docsDir =
        customDocumentsDir ?? await getApplicationDocumentsDirectory();
    if (!docsDir.existsSync()) {
      docsDir.createSync(recursive: true);
    }
    final safeUserId = sanitizeUserId(userId);
    return File(p.join(docsDir.path, 'note_notification_ids_$safeUserId.json'));
  }

  Map<String, int> _readMap(File file) {
    if (!file.existsSync()) return {};
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map<String, dynamic>) return {};
      final result = <String, int>{};
      for (final entry in decoded.entries) {
        final value = entry.value;
        if (value is num) {
          final intVal = value.toInt();
          if (intVal >= minNoteId && intVal <= maxNoteId) {
            result[entry.key] = intVal;
          }
        }
      }
      return result;
    } catch (_) {
      return {};
    }
  }

  void _writeMapAtomic(File file, Map<String, int> map) {
    final tempFile = File('${file.path}.tmp');
    tempFile.writeAsStringSync(jsonEncode(map), flush: true);
    if (file.existsSync()) {
      file.deleteSync();
    }
    tempFile.renameSync(file.path);
  }

  /// Returns the persisted notification ID for [noteId] under [userId], or
  /// allocates a deterministic, collision-free ID in [minNoteId, maxNoteId]
  /// and persists it immediately.
  Future<int> getOrAllocateId({
    required String userId,
    required String noteId,
  }) async {
    if (userId.isEmpty || noteId.isEmpty) {
      throw ArgumentError('userId and noteId must be non-empty');
    }
    final file = await _storeFileForUser(userId);
    final map = _readMap(file);
    final existing = map[noteId];
    if (existing != null && existing >= minNoteId && existing <= maxNoteId) {
      return existing;
    }

    final usedIds = map.values.toSet();
    final seed = computeDeterministicSeed(userId: userId, noteId: noteId);
    final baseOffset = seed - minNoteId;

    int? allocated;
    for (var probe = 0; probe < slotCount; probe++) {
      final candidate = minNoteId + ((baseOffset + probe) % slotCount);
      if (!usedIds.contains(candidate)) {
        allocated = candidate;
        break;
      }
    }

    if (allocated == null) {
      throw StateError('Note notification ID space exhausted for user $userId');
    }

    map[noteId] = allocated;
    _writeMapAtomic(file, map);
    return allocated;
  }

  /// Returns the persisted notification ID for [noteId] under [userId], or
  /// `null` if none has been allocated.
  Future<int?> getExistingId({
    required String userId,
    required String noteId,
  }) async {
    if (userId.isEmpty || noteId.isEmpty) return null;
    final file = await _storeFileForUser(userId);
    final map = _readMap(file);
    return map[noteId];
  }

  /// Removes [noteId]'s persisted notification ID mapping (used on permanent
  /// deletion, not on temporary trashing).
  Future<void> removeNoteId({
    required String userId,
    required String noteId,
  }) async {
    if (userId.isEmpty || noteId.isEmpty) return;
    final file = await _storeFileForUser(userId);
    if (!file.existsSync()) return;
    final map = _readMap(file);
    if (map.remove(noteId) != null) {
      _writeMapAtomic(file, map);
    }
  }

  /// Returns an unmodifiable copy of all allocated `{noteId: notificationId}`
  /// mappings for [userId].
  Future<Map<String, int>> getAllMappings({required String userId}) async {
    if (userId.isEmpty) return const {};
    final file = await _storeFileForUser(userId);
    return Map<String, int>.unmodifiable(_readMap(file));
  }

  /// Permanently deletes the persisted ID mapping file (and any `.tmp` file)
  /// for [userId] during account deletion, without touching other users' files.
  Future<void> deleteStoreForUser(String userId) async {
    if (userId.isEmpty) return;
    final file = await _storeFileForUser(userId);
    for (final candidate in [file, File('${file.path}.tmp')]) {
      try {
        if (candidate.existsSync()) {
          candidate.deleteSync();
        }
      } catch (_) {}
    }
  }
}
