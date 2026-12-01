import 'dart:convert';
import 'dart:io';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../repositories/folders_repository.dart';
import '../../repositories/notes_repository.dart';
import '../../repositories/tasks_repository.dart';
import '../database_service.dart';
import '../session_manager.dart';
import '../storage_service.dart';
import 'attachment_uri_resolver.dart';
import 'backup_format.dart';
import 'backup_integrity.dart';
import 'backup_manifest.dart';
import 'backup_result.dart';
import 'backup_serializer.dart';
import 'backup_validator.dart';
import 'zip_encoder.dart';

/// Execution mode for backup creation.
enum BackupMode {
  /// Interactive user backup: strictly fails fast if any referenced local attachment is missing.
  manual,

  /// Unattended background backup: skips missing attachment binaries, records a warning,
  /// and preserves original URI references so validation and other data remain intact.
  automatic,
}

/// BackupEngine — Orchestrator for local .qnb backup creation and packaging.
///
/// Workflow:
/// 1. Resolves active user session identity.
/// 2. Reads active user folders, notes, and tasks via an atomic DatabaseBackupSnapshot.
/// 3. Normalizes rich text content & collects local image attachments.
/// 4. Evaluates attachment policy (fails fast for manual, skips and warns for automatic).
/// 5. Executes uncompressed sizing and filesystem disk-space preflight checks.
/// 6. Computes cryptographic SHA-256 digests and constructs BackupManifest.
/// 7. Encodes container via pure-Dart ZipEncoder.
/// 8. Writes to temporary file `.qnb.tmp`.
/// 9. Executes independent post-creation BackupValidator check.
/// 10. Atomically renames temporary file to final `.qnb` backup file.
class BackupEngine {
  final SessionManager _sessionManager;
  final DatabaseService _dbService;
  final Future<int?> Function(Directory dir)? _diskSpaceChecker;
  final int _maxUncompressedSizeLimit;

  BackupEngine({
    FoldersRepository? foldersRepo,
    NotesRepository? notesRepo,
    TasksRepository? tasksRepo,
    SessionManager? sessionManager,
    DatabaseService? dbService,
    Future<int?> Function(Directory dir)? diskSpaceChecker,
    int? maxUncompressedSizeLimit,
  })  : _sessionManager = sessionManager ?? SessionManager(),
        _dbService = dbService ?? DatabaseService.instance,
        _diskSpaceChecker = diskSpaceChecker,
        _maxUncompressedSizeLimit = maxUncompressedSizeLimit ??
            BackupValidator.maxTotalUncompressedSize;

  /// Default filesystem space checker using `df` on supported POSIX systems.
  static Future<int?> _defaultDiskSpaceChecker(Directory dir) async {
    try {
      if (Platform.isLinux || Platform.isAndroid || Platform.isMacOS) {
        final result = await Process.run('df', ['-k', dir.path]);
        if (result.exitCode == 0) {
          final lines = (result.stdout as String).trim().split('\n');
          if (lines.length >= 2) {
            final tokens = lines[1].trim().split(RegExp(r'\s+'));
            if (tokens.length >= 4) {
              final availKb = int.tryParse(tokens[3]);
              if (availKb != null) {
                return availKb * 1024;
              }
            }
          }
        }
      }
    } catch (_) {}
    return null;
  }

  /// Creates a complete, portable .qnb local backup file for the currently active user.
  Future<BackupResult> createBackup({
    Directory? customBackupDir,
    Directory? customDocumentsDir,
    BackupMode mode = BackupMode.manual,
  }) async {
    final activeUserId = _sessionManager.activeUserId;
    if (activeUserId == null || activeUserId.isEmpty) {
      return BackupResult.failure(
          error: 'No active canonical user session exists for backup');
    }

    File? tempFile;
    final missingAttachments = <String>[];

    try {
      // ── 1. Resolve Identity Metadata ─────────────────────────────────────
      var provider = 'offline';
      var providerUserIdHash = BackupIntegrity.sha256String(activeUserId);
      String? userEmail;

      final db = await _dbService.database;

      final identityMaps = await db.query(
        'user_identities',
        where: 'userId = ?',
        whereArgs: [activeUserId],
        limit: 1,
      );

      if (identityMaps.isNotEmpty) {
        final idMap = identityMaps.first;
        provider = idMap['provider'] as String? ?? 'google';
        final pUserId = idMap['providerUserId'] as String? ?? '';
        providerUserIdHash = BackupIntegrity.sha256String(pUserId);
        userEmail = idMap['email'] as String?;
      }

      final profileMaps = await db.query(
        'user_profiles',
        where: 'userId = ?',
        whereArgs: [activeUserId],
        limit: 1,
      );

      if (profileMaps.isNotEmpty) {
        userEmail ??= profileMaps.first['email'] as String?;
      }

      // ── 2. Collect Entities via Atomic Database Snapshot ──────────────────
      final snapshot = await _dbService.getBackupSnapshot(activeUserId);
      final allFolders = snapshot.allFolders;
      final allNotes = snapshot.allNotes;
      final allTasks = snapshot.allTasks;

      // ── 3. Collect Local Attachment Files ───────────────────────────────
      final lockedNoteCount = allNotes.where((n) => n.isLocked).length;
      final docsDir =
          customDocumentsDir ?? await getApplicationDocumentsDirectory();
      final attachmentEntries = <String, List<int>>{};
      final entryKeyByLowerPath = <String, String>{};
      final uriOverridesByNoteId = <String, Map<String, String>>{};
      final pendingAttachments = <_PendingAttachmentRef>[];
      final reservedLowerBasenames = <String>{};

      void collectAttachmentRef(String noteId, String rawUri) {
        final trimmed = rawUri.trim();
        if (trimmed.isEmpty) return;

        final norm = BackupSerializer.normalizeAttachmentUri(
          trimmed,
          docsDirPath: docsDir.path,
        );
        if (!norm.startsWith(BackupFormat.attachmentSchemePrefix)) return;

        final baseFilename =
            norm.substring(BackupFormat.attachmentSchemePrefix.length);
        if (baseFilename.isEmpty) return;

        final explicitLocalPath = _resolveLocalSourcePath(trimmed);
        final candidatePaths = <String>[
          if (explicitLocalPath != null &&
              explicitLocalPath.isNotEmpty &&
              p.isAbsolute(explicitLocalPath) &&
              File(explicitLocalPath).existsSync())
            explicitLocalPath,
          ...AttachmentUriResolver.candidatePathsForAttachment(
            docsDir.path,
            baseFilename,
            includeDecodedCandidates: false,
          ),
          ...AttachmentUriResolver.candidatePathsForAttachment(
            docsDir.path,
            baseFilename,
            includeDecodedCandidates: true,
          ),
          if (explicitLocalPath != null && explicitLocalPath.isNotEmpty)
            explicitLocalPath,
        ];

        File? foundFile;
        for (final candidate in candidatePaths) {
          final file = File(candidate);
          if (file.existsSync()) {
            foundFile = file;
            break;
          }
        }

        if (foundFile != null) {
          reservedLowerBasenames.add(baseFilename.toLowerCase());
        }

        pendingAttachments.add(_PendingAttachmentRef(
          noteId: noteId,
          rawUri: trimmed,
          baseFilename: baseFilename,
          foundFile: foundFile,
        ));
      }

      for (final note in allNotes) {
        for (final img in AttachmentUriResolver.findMarkdownImages(note.content)) {
          collectAttachmentRef(note.id, img.destination);
        }

        for (final attMap in note.attachments) {
          final pathStr =
              attMap['path'] as String? ?? attMap['url'] as String? ?? '';
          if (pathStr.isNotEmpty) {
            collectAttachmentRef(note.id, pathStr);
          }
          final urlStr = attMap['url'] as String? ?? '';
          if (urlStr.isNotEmpty && urlStr != pathStr) {
            collectAttachmentRef(note.id, urlStr);
          }
        }
      }

      final disambiguatedNameBySourcePath = <String, String>{};
      for (final item in pendingAttachments) {
        final foundFile = item.foundFile;
        if (foundFile == null) {
          if (!missingAttachments.contains(item.baseFilename)) {
            missingAttachments.add(item.baseFilename);
          }
          continue;
        }

        final sourcePath = p.normalize(foundFile.path);
        final alreadyAssigned = disambiguatedNameBySourcePath[sourcePath];
        if (alreadyAssigned != null) {
          if (alreadyAssigned != item.baseFilename) {
            uriOverridesByNoteId.putIfAbsent(
              item.noteId,
              () => <String, String>{},
            )[item.rawUri] =
                '${BackupFormat.attachmentSchemePrefix}$alreadyAssigned';
          }
          continue;
        }

        final bytes = foundFile.readAsBytesSync();
        var archiveFilename = item.baseFilename;
        var archivePath =
            '${BackupFormat.attachmentsDirectory}/$archiveFilename';
        final lowerArchivePath = archivePath.toLowerCase();
        final existingKey = entryKeyByLowerPath[lowerArchivePath];
        final existingBytes =
            existingKey == null ? null : attachmentEntries[existingKey];

        if (existingBytes == null) {
          attachmentEntries[archivePath] = bytes;
          entryKeyByLowerPath[lowerArchivePath] = archivePath;
          disambiguatedNameBySourcePath[sourcePath] = archiveFilename;
        } else if (_bytesEqual(existingBytes, bytes)) {
          final existingFilename = existingKey!
              .substring(BackupFormat.attachmentsDirectory.length + 1);
          disambiguatedNameBySourcePath[sourcePath] = existingFilename;
          if (existingFilename != item.baseFilename) {
            uriOverridesByNoteId.putIfAbsent(
              item.noteId,
              () => <String, String>{},
            )[item.rawUri] =
                '${BackupFormat.attachmentSchemePrefix}$existingFilename';
          }
        } else {
          final dir = p.posix.dirname(item.baseFilename);
          final dirPrefix = dir == '.' ? '' : '$dir/';
          final stem = p.posix.basenameWithoutExtension(item.baseFilename);
          final ext = p.posix.extension(item.baseFilename);
          var suffix = 2;
          while (true) {
            final candidate = '$dirPrefix${stem}_$suffix$ext';
            final candidateArchivePath =
                '${BackupFormat.attachmentsDirectory}/$candidate';
            final candidateLowerPath = candidateArchivePath.toLowerCase();
            if (!entryKeyByLowerPath.containsKey(candidateLowerPath) &&
                !reservedLowerBasenames.contains(candidate.toLowerCase())) {
              archiveFilename = candidate;
              archivePath = candidateArchivePath;
              reservedLowerBasenames.add(candidate.toLowerCase());
              entryKeyByLowerPath[candidateLowerPath] = candidateArchivePath;
              break;
            }
            suffix++;
          }

          attachmentEntries[archivePath] = bytes;
          disambiguatedNameBySourcePath[sourcePath] = archiveFilename;
          uriOverridesByNoteId.putIfAbsent(
            item.noteId,
            () => <String, String>{},
          )[item.rawUri] =
              '${BackupFormat.attachmentSchemePrefix}$archiveFilename';
        }
      }

      // ── Attachment Policy Evaluation ──────────────────────────────────
      if (missingAttachments.isNotEmpty) {
        if (mode == BackupMode.manual) {
          // Manual mode: Strict fail-fast behavior
          return BackupResult.failure(
            error:
                'Backup failed due to missing local attachment asset(s): ${missingAttachments.join(", ")}',
            skippedAttachments: missingAttachments,
          );
        }
        // BackupMode.automatic:
        // Continues execution. Option A preserves the original reference representation
        // so that no dangling attachment:// reference is emitted, keeping BackupValidator satisfied.
      }

      // ── 4. Serialize Entities & Compute SHA-256 Checksums ───────────────
      final skippedSet =
          mode == BackupMode.automatic && missingAttachments.isNotEmpty
              ? missingAttachments.toSet()
              : null;

      final foldersJson = BackupSerializer.serializeFolders(allFolders);
      final notesJson = BackupSerializer.serializeNotes(
        allNotes,
        skippedFilenames: skippedSet,
        docsDirPath: docsDir.path,
        uriOverridesByNoteId:
            uriOverridesByNoteId.isEmpty ? null : uriOverridesByNoteId,
      );
      final tasksJson = BackupSerializer.serializeTasks(allTasks);

      final foldersBytes = utf8.encode(foldersJson);
      final notesBytes = utf8.encode(notesJson);
      final tasksBytes = utf8.encode(tasksJson);

      final checksumsMap = <String, String>{
        BackupFormat.foldersDataFileName:
            BackupIntegrity.sha256Bytes(foldersBytes),
        BackupFormat.notesDataFileName: BackupIntegrity.sha256Bytes(notesBytes),
        BackupFormat.tasksDataFileName: BackupIntegrity.sha256Bytes(tasksBytes),
      };

      for (final attPath in attachmentEntries.keys) {
        checksumsMap[attPath] =
            BackupIntegrity.sha256Bytes(attachmentEntries[attPath]!);
      }

      final backupId = 'bkp_${const Uuid().v4()}';
      final nowUtc = DateTime.now().toUtc();

      final manifestObj = BackupManifest(
        formatVersion: BackupFormat.formatVersion,
        backupId: backupId,
        createdAt: nowUtc,
        databaseSchemaVersion: BackupFormat.databaseSchemaVersion,
        appVersion: BackupFormat.defaultAppVersion,
        identity: BackupManifestIdentity(
          provider: provider,
          providerUserIdHash: providerUserIdHash,
          email: userEmail,
        ),
        contents: BackupContentCounts(
          folders: allFolders.length,
          notes: allNotes.length,
          tasks: allTasks.length,
          attachments: attachmentEntries.length,
        ),
        checksums: checksumsMap,
      );

      final manifestChecksum = manifestObj.computeManifestChecksum();
      checksumsMap['manifest'] = manifestChecksum;

      final finalManifest = BackupManifest(
        formatVersion: manifestObj.formatVersion,
        backupId: manifestObj.backupId,
        createdAt: manifestObj.createdAt,
        databaseSchemaVersion: manifestObj.databaseSchemaVersion,
        appVersion: manifestObj.appVersion,
        hashAlgorithm: manifestObj.hashAlgorithm,
        identity: manifestObj.identity,
        contents: manifestObj.contents,
        checksums: checksumsMap,
      );

      final manifestBytes = utf8.encode(finalManifest.toJsonString());

      // ── 5. Sizing & Disk-Space Preflight ──────────────────────────────────
      var totalAttachmentsSize = 0;
      for (final bytes in attachmentEntries.values) {
        totalAttachmentsSize += bytes.length;
      }
      final totalUncompressedSize = manifestBytes.length +
          foldersBytes.length +
          notesBytes.length +
          tasksBytes.length +
          totalAttachmentsSize;

      // 1. Check against BackupValidator hard limits before expensive ZIP allocation
      if (totalUncompressedSize > _maxUncompressedSizeLimit) {
        return BackupResult.failure(
          error:
              'Backup payload uncompressed size ($totalUncompressedSize bytes) exceeds '
              'maximum allowed limit ($_maxUncompressedSizeLimit bytes).',
          skippedAttachments: missingAttachments,
        );
      }

      final totalEntriesCount = 4 + attachmentEntries.length;
      if (totalEntriesCount > BackupValidator.maxEntryCount) {
        return BackupResult.failure(
          error:
              'Backup payload entry count ($totalEntriesCount entries) exceeds '
              'maximum allowed limit (${BackupValidator.maxEntryCount} entries).',
          skippedAttachments: missingAttachments,
        );
      }

      final backupDir =
          customBackupDir ?? Directory(p.join(docsDir.path, 'backups'));
      if (!backupDir.existsSync()) {
        backupDir.createSync(recursive: true);
      }

      // 2. Check available filesystem space before allocating ZIP buffer & writing temp file
      final spaceChecker = _diskSpaceChecker ?? _defaultDiskSpaceChecker;
      final availableDiskSpace = await spaceChecker(backupDir);
      if (availableDiskSpace != null &&
          availableDiskSpace < totalUncompressedSize) {
        return BackupResult.failure(
          error:
              'Insufficient disk space for backup: required at least $totalUncompressedSize bytes, '
              'but only $availableDiskSpace bytes available.',
          skippedAttachments: missingAttachments,
        );
      }

      // ── 6. Encode ZIP Container ──────────────────────────────────────────
      final zipEntries = <ZipInputEntry>[
        ZipInputEntry(
            name: BackupFormat.manifestFileName, bytes: manifestBytes),
        ZipInputEntry(
            name: BackupFormat.foldersDataFileName, bytes: foldersBytes),
        ZipInputEntry(name: BackupFormat.notesDataFileName, bytes: notesBytes),
        ZipInputEntry(name: BackupFormat.tasksDataFileName, bytes: tasksBytes),
      ];

      for (final attPath in attachmentEntries.keys) {
        zipEntries.add(
            ZipInputEntry(name: attPath, bytes: attachmentEntries[attPath]!));
      }

      final zipBytes = ZipEncoder.encode(zipEntries);

      // ── 7. Write Temporary File ──────────────────────────────────────────
      final timestampStr = DateFormat('yyyyMMdd_HHmmss').format(nowUtc);
      final filename = _resolveUniqueBackupFilename(
        backupDir,
        'quick_notes_backup_$timestampStr',
      );
      final tempFilePath = p.join(backupDir.path, '$filename.tmp');
      final finalFilePath = p.join(backupDir.path, filename);

      tempFile = File(tempFilePath);
      tempFile.writeAsBytesSync(zipBytes, flush: true);

      // ── 8. Post-Creation Independent Validation ──────────────────────────
      final inputMap = <String, List<int>>{
        BackupFormat.manifestFileName: manifestBytes,
        BackupFormat.foldersDataFileName: foldersBytes,
        BackupFormat.notesDataFileName: notesBytes,
        BackupFormat.tasksDataFileName: tasksBytes,
      };
      inputMap.addAll(attachmentEntries);

      final archiveInput = BackupArchiveInput(inputMap);
      final validationResult = await BackupValidator.validate(
        archiveInput: archiveInput,
        expectedProviderUserIdHash: providerUserIdHash,
        toleratedMissingAttachments:
            mode == BackupMode.automatic ? missingAttachments.toSet() : null,
      );

      if (!validationResult.isValid) {
        if (tempFile.existsSync()) tempFile.deleteSync();
        return BackupResult.failure(
          error: 'Post-creation validation check failed',
          validationResult: validationResult,
          skippedAttachments: missingAttachments,
        );
      }

      // ── 9. Atomic Placement ──────────────────────────────────────────────
      tempFile.renameSync(finalFilePath);
      final finalFile = File(finalFilePath);
      final backupWarnings = <String>[
        if (lockedNoteCount > 0)
          '$lockedNoteCount vault-locked note(s) remain encrypted with this device\'s Vault key. '
              'The Vault key is never included in backups, so encrypted vault content cannot be decrypted after reinstall or key loss, '
              'and inline images inside encrypted note bodies cannot be inspected or included as attachments.',
        if (mode == BackupMode.automatic && missingAttachments.isNotEmpty)
          '${missingAttachments.length} missing local attachment asset(s) could not be packaged in automatic backup: '
              '${missingAttachments.join(", ")}.',
      ];

      return BackupResult.success(
        filePath: finalFilePath,
        backupId: backupId,
        createdAt: nowUtc,
        fileSize: finalFile.lengthSync(),
        noteCount: allNotes.length,
        folderCount: allFolders.length,
        taskCount: allTasks.length,
        attachmentCount: attachmentEntries.length,
        validationResult: validationResult,
        skippedAttachments: missingAttachments,
        lockedNoteCount: lockedNoteCount,
        warnings: backupWarnings,
      );
    } catch (e) {
      if (tempFile != null && tempFile.existsSync()) {
        try {
          tempFile.deleteSync();
        } catch (_) {}
      }
      return BackupResult.failure(
        error: 'BackupEngine error: ${e.toString()}',
        skippedAttachments: missingAttachments,
      );
    }
  }

  /// Resolves a local file URI or raw filesystem path (e.g. legacy Android cache path)
  /// without touching remote, asset, or `attachment://` references.
  static String? _resolveLocalSourcePath(String rawUri) {
    final trimmed = rawUri.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith(BackupFormat.attachmentSchemePrefix)) return null;

    final lower = trimmed.toLowerCase();
    if (lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('data:') ||
        lower.startsWith('assets/') ||
        lower.startsWith('blob:')) {
      return null;
    }

    return StorageService.normalizeLocalFilePath(trimmed);
  }

  static String _resolveUniqueBackupFilename(
    Directory backupDir,
    String baseStem,
  ) {
    final defaultName = '$baseStem${BackupFormat.fileExtension}';
    if (!File(p.join(backupDir.path, defaultName)).existsSync() &&
        !File(p.join(backupDir.path, '$defaultName.tmp')).existsSync()) {
      return defaultName;
    }

    var sequence = 2;
    while (true) {
      final candidate = '${baseStem}_$sequence${BackupFormat.fileExtension}';
      if (!File(p.join(backupDir.path, candidate)).existsSync() &&
          !File(p.join(backupDir.path, '$candidate.tmp')).existsSync()) {
        return candidate;
      }
      sequence++;
    }
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

class _PendingAttachmentRef {
  final String noteId;
  final String rawUri;
  final String baseFilename;
  final File? foundFile;

  const _PendingAttachmentRef({
    required this.noteId,
    required this.rawUri,
    required this.baseFilename,
    required this.foundFile,
  });
}
