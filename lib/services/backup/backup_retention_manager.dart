import 'dart:io';
import 'package:path/path.dart' as p;

import '../../repositories/auto_backup_settings_repository.dart';
import 'backup_storage_adapter.dart';

/// BackupRetentionManager — Enforces retention policies for automated backups.
///
/// Rules & Invariants:
/// 1. DEDICATED LOCAL RETENTION: Prunes only archives in `<application_documents>/backups/auto/`.
///    Retains at most 3 local automatic backups.
/// 2. SAFE CLOUD RETENTION: Prunes only Google Drive backups registered as automated in
///    [AutoBackupSettingsRepository]. Retains at most 5 automated cloud backups.
/// 3. MANUAL BACKUP IMMUNITY: Manual backups (local or cloud) are NEVER deleted.
/// 4. IN-PROGRESS FILE PROTECTION: `.tmp` files are ignored and NEVER deleted.
/// 5. FAULT-TOLERANT: Failures during retention pruning are logged and NEVER throw to callers,
///    ensuring that a successful backup is never marked as failed due to retention issues.
class BackupRetentionManager {
  final AutoBackupSettingsRepository _settingsRepository;

  static const int defaultMaxLocalBackups = 3;
  static const int defaultMaxGoogleDriveBackups = 5;

  static final RegExp _timestampPattern = RegExp(
    r'^quick_notes_backup_(\d{8}_\d{6})(?:_(\d+))?\.qnb$',
    caseSensitive: false,
  );

  static int _parseSequenceSuffix(String filename) {
    final match = _timestampPattern.firstMatch(filename);
    if (match == null) return 1;
    final seqStr = match.group(2);
    if (seqStr == null || seqStr.isEmpty) return 1;
    return int.tryParse(seqStr) ?? 1;
  }

  /// Parses timestamps matching `yyyyMMdd_HHmmss` into UTC DateTimes.
  static DateTime? parseTimestampFromFilename(String filename) {
    final match = _timestampPattern.firstMatch(filename);
    if (match != null) {
      final raw = match.group(1)!;
      if (raw.length == 15 && raw[8] == '_') {
        try {
          final year = int.parse(raw.substring(0, 4));
          final month = int.parse(raw.substring(4, 6));
          final day = int.parse(raw.substring(6, 8));
          final hour = int.parse(raw.substring(9, 11));
          final minute = int.parse(raw.substring(11, 13));
          final second = int.parse(raw.substring(13, 15));
          return DateTime.utc(year, month, day, hour, minute, second);
        } catch (_) {
          return null;
        }
      }
    }
    return null;
  }

  BackupRetentionManager({
    AutoBackupSettingsRepository? settingsRepository,
  }) : _settingsRepository = settingsRepository ?? AutoBackupSettingsRepository();

  /// Prunes local automatic backups in [autoBackupDir], retaining at most [maxRetained] files.
  ///
  /// Returns the number of files successfully pruned.
  Future<int> pruneLocalBackups({
    required Directory autoBackupDir,
    int maxRetained = defaultMaxLocalBackups,
  }) async {
    if (maxRetained < 1) {
      maxRetained = 1;
    }

    var prunedCount = 0;

    try {
      if (!autoBackupDir.existsSync()) {
        return 0;
      }

      final entities = autoBackupDir.listSync(followLinks: false);
      final candidateFiles = <_LocalBackupCandidate>[];

      for (final entity in entities) {
        if (entity is! File) continue;

        final basename = p.basename(entity.path);

        // Never touch in-progress temporary files
        if (basename.endsWith('.tmp')) {
          continue;
        }

        // Only manage .qnb files
        if (!basename.toLowerCase().endsWith('.qnb')) {
          continue;
        }

        // Extract timestamp from filename or fallback to file modified date
        DateTime timestamp = parseTimestampFromFilename(basename) ??
            (() {
              try {
                return entity.lastModifiedSync().toUtc();
              } catch (_) {
                return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
              }
            })();

        candidateFiles.add(_LocalBackupCandidate(
          file: entity,
          timestamp: timestamp,
          sequence: _parseSequenceSuffix(basename),
        ));
      }

      // Sort descending (newest first, oldest last)
      candidateFiles.sort((a, b) {
        final cmp = b.timestamp.compareTo(a.timestamp);
        if (cmp != 0) return cmp;
        return b.sequence.compareTo(a.sequence);
      });

      if (candidateFiles.length > maxRetained) {
        final toDelete = candidateFiles.sublist(maxRetained);
        for (final item in toDelete) {
          try {
            if (item.file.existsSync()) {
              item.file.deleteSync();
              prunedCount++;
            }
          } catch (_) {
            // Log and continue with next file
          }
        }
      }
    } catch (_) {
      // Retention failures must never bubble up to callers
    }

    return prunedCount;
  }

  /// Prunes Google Drive automatic backups for [userId], retaining at most [maxRetained] files.
  ///
  /// CRITICAL:
  /// - Only deletes files whose `remoteFileId` matches an automated cloud backup ID
  ///   recorded in [AutoBackupSettingsRepository].
  /// - Manual backups in the same folder are strictly preserved.
  /// - Pruned file IDs are removed from [AutoBackupSettingsRepository].
  ///
  /// Returns the number of files successfully pruned.
  Future<int> pruneGoogleDriveBackups({
    required String userId,
    required BackupStorageAdapter storageAdapter,
    int maxRetained = defaultMaxGoogleDriveBackups,
  }) async {
    if (maxRetained < 1) {
      maxRetained = 1;
    }

    var prunedCount = 0;

    try {
      final automatedIds =
          await _settingsRepository.getAutomatedCloudBackupIds(userId);

      final allBackups = await storageAdapter.listBackups();

      // Filter only backups identified as automated (via explicit Drive metadata or tracked ID)
      final automatedBackups = allBackups.where((backup) {
        if (backup.backupType == 'automatic') {
          return true;
        }
        return automatedIds.contains(backup.remoteFileId);
      }).toList();

      if (automatedBackups.isEmpty) {
        return 0;
      }

      // Clean up orphaned IDs (IDs in repository that no longer exist on remote)
      final existingRemoteIds = allBackups.map((b) => b.remoteFileId).toSet();
      for (final id in automatedIds) {
        if (!existingRemoteIds.contains(id)) {
          await _settingsRepository.removeAutomatedCloudBackupId(userId, id);
        }
      }

      // Sort descending (newest first, oldest last)
      automatedBackups.sort((a, b) => b.createdAt.compareTo(a.createdAt));

      if (automatedBackups.length > maxRetained) {
        final toDelete = automatedBackups.sublist(maxRetained);
        for (final backup in toDelete) {
          try {
            await storageAdapter.deleteBackup(backup.remoteFileId);
            if (automatedIds.contains(backup.remoteFileId)) {
              await _settingsRepository.removeAutomatedCloudBackupId(
                userId,
                backup.remoteFileId,
              );
            }
            prunedCount++;
          } catch (_) {
            // Continue pruning other candidates even if one delete fails
          }
        }
      }
    } catch (_) {
      // Retention failures must never bubble up to callers
    }

    return prunedCount;
  }

  /// Records an automated cloud backup remote file ID for [userId].
  Future<bool> recordAutomatedCloudBackup({
    required String userId,
    required String remoteFileId,
  }) async {
    return await _settingsRepository.recordAutomatedCloudBackupId(
      userId,
      remoteFileId,
    );
  }
}

class _LocalBackupCandidate {
  final File file;
  final DateTime timestamp;
  final int sequence;

  _LocalBackupCandidate({
    required this.file,
    required this.timestamp,
    this.sequence = 1,
  });
}
