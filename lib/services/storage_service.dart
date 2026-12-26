import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import 'backup/attachment_uri_resolver.dart';
import 'database_service.dart';
import 'vault_service.dart';

class StorageService {
  static int _persistSequence = 0;
  static const Uuid _uuid = Uuid();

  /// Generates a collision-safe `.m4a` filename for temporary voice-recording
  /// staging prior to finalization via [persistAudioFile].
  static String createAudioStagingFilename() {
    return 'voice_staging_${_uuid.v4()}.m4a';
  }

  /// Extracts candidate audio path/URI strings from a note's `attachments` list.
  static List<String> extractAudioAttachmentPaths(
    Iterable<Map<String, dynamic>> attachments,
  ) {
    final result = <String>[];
    for (final entry in attachments) {
      final type = entry['type']?.toString().toLowerCase() ?? '';
      final isVoice = type == 'voice' || type == 'audio';
      for (final key in const ['path', 'url']) {
        final raw = entry[key]?.toString().trim() ?? '';
        if (raw.isEmpty) continue;
        if (isVoice || AttachmentUriResolver.isAudioAttachmentPath(raw)) {
          result.add(raw);
        }
      }
    }
    return result;
  }

  /// Safely deletes managed audio files under `<appDocuments>/audio/` that are
  /// no longer referenced by any surviving note.
  ///
  /// Guarantees:
  /// - Never deletes files outside `<appDocuments>/audio/`.
  /// - Never deletes a file still referenced by [survivingReferencedPaths].
  /// - Handles missing files and per-file deletion failures gracefully without
  ///   throwing or corrupting note deletion.
  static Future<int> cleanupUnreferencedAudioFiles({
    required Iterable<String> candidatePaths,
    required Iterable<String> survivingReferencedPaths,
    Directory? customDocumentsDir,
  }) async {
    final candidatesList = candidatePaths
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (candidatesList.isEmpty) return 0;

    final String docsDirPath;
    if (customDocumentsDir != null) {
      docsDirPath = customDocumentsDir.path;
    } else {
      try {
        docsDirPath = (await getApplicationDocumentsDirectory()).path;
      } catch (_) {
        return 0;
      }
    }

    final audioDirPath = normalize(join(docsDirPath, 'audio'));
    final audioDirKey = _pathComparisonKey(audioDirPath);

    String? canonicalManagedAudioPath(String rawPathOrUri) {
      final resolved = AttachmentUriResolver.resolveLocalPathSync(
        rawPathOrUri,
        docsDirPath: docsDirPath,
      );
      if (resolved.trim().isEmpty) return null;
      final normalized = normalize(resolved);
      final parentKey = _pathComparisonKey(dirname(normalized));
      if (parentKey != audioDirKey) return null;
      if (!AttachmentUriResolver.isAudioAttachmentPath(normalized)) return null;
      return normalized;
    }

    final protectedKeys = <String>{};
    for (final ref in survivingReferencedPaths) {
      final managed = canonicalManagedAudioPath(ref);
      if (managed != null) {
        protectedKeys.add(_pathComparisonKey(managed));
      }
    }

    final seenCandidateKeys = <String>{};
    var deletedCount = 0;
    for (final rawCandidate in candidatesList) {
      final managed = canonicalManagedAudioPath(rawCandidate);
      if (managed == null) continue;
      final key = _pathComparisonKey(managed);
      if (!seenCandidateKeys.add(key)) continue;
      if (protectedKeys.contains(key)) continue;

      try {
        final file = File(managed);
        if (file.existsSync()) {
          await file.delete();
          deletedCount++;
        }
      } catch (_) {
        // Best-effort cleanup; never break note deletion.
      }
    }
    return deletedCount;
  }

  /// Finalizes a staged voice recording into durable app-private
  /// `<appDocuments>/audio/` storage using a collision-safe UUID `.m4a`
  /// filename and returns its persisted file path.
  ///
  /// Uses an atomic rename when supported by the filesystem, falling back to
  /// copy + size verification before removing the staging file. Throws an
  /// explicit exception if the source is missing, empty, or cannot be written.
  static Future<String> persistAudioFile(
    String sourcePathOrUri, {
    Directory? customDocumentsDir,
    String Function()? idGenerator,
  }) async {
    final trimmed = sourcePathOrUri.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('Audio source path must not be empty');
    }

    final sourcePath = normalizeLocalFilePath(trimmed);
    final sourceFile = File(sourcePath);
    if (!sourceFile.existsSync()) {
      throw FileSystemException('Source audio file does not exist', sourcePath);
    }

    final sourceLength = await sourceFile.length();
    if (sourceLength <= 0) {
      throw FileSystemException('Source audio file is empty', sourcePath);
    }

    final docsDir =
        customDocumentsDir ?? await getApplicationDocumentsDirectory();
    final audioDir = Directory(join(docsDir.path, 'audio'));
    if (!audioDir.existsSync()) {
      audioDir.createSync(recursive: true);
    }

    if (normalize(sourceFile.parent.path) == normalize(audioDir.path)) {
      return sourceFile.path;
    }

    const ext = '.m4a';
    final nextId = idGenerator ?? _uuid.v4;

    File destFile;
    var attempts = 0;
    do {
      final candidateId = attempts == 0
          ? nextId()
          : '${nextId()}_${DateTime.now().microsecondsSinceEpoch}_$attempts';
      destFile = File(join(audioDir.path, 'voice_$candidateId$ext'));
      attempts++;
    } while (destFile.existsSync());

    // Prefer atomic rename on the same filesystem.
    try {
      final renamed = await sourceFile.rename(destFile.path);
      if (!renamed.existsSync() || (await renamed.length()) != sourceLength) {
        throw FileSystemException(
          'Persisted audio file failed post-rename integrity verification',
          renamed.path,
        );
      }
      return renamed.path;
    } on FileSystemException {
      // Fall back to copy + verify + staging cleanup (e.g., cross-filesystem EXDEV).
      try {
        final copied = await sourceFile.copy(destFile.path);
        final copiedLength =
            copied.existsSync() ? await copied.length() : -1;
        if (copiedLength != sourceLength) {
          if (copied.existsSync()) {
            try {
              await copied.delete();
            } catch (_) {}
          }
          throw FileSystemException(
            'Persisted audio file failed post-copy integrity verification',
            copied.path,
          );
        }
        try {
          await sourceFile.delete();
        } catch (_) {
          // Best-effort staging cleanup after durable destination is verified.
        }
        return copied.path;
      } catch (e) {
        if (destFile.existsSync()) {
          try {
            if ((await destFile.length()) != sourceLength) {
              await destFile.delete();
            }
          } catch (_) {}
        }
        rethrow;
      }
    }
  }

  /// Copies a locally picked image file (for example from Android's volatile
  /// picker cache) into persistent `<appDocuments>/images/` storage and returns
  /// its persisted file path.
  ///
  /// If [sourcePathOrUri] already exists inside `<appDocuments>/images/`, its
  /// canonical path is returned without duplicating the file.
  static Future<String> persistImageFile(
    String sourcePathOrUri, {
    Directory? customDocumentsDir,
  }) async {
    final trimmed = sourcePathOrUri.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('Image source path must not be empty');
    }

    final sourcePath = normalizeLocalFilePath(trimmed);
    final sourceFile = File(sourcePath);
    if (!sourceFile.existsSync()) {
      throw FileSystemException('Source image file does not exist', sourcePath);
    }

    final docsDir =
        customDocumentsDir ?? await getApplicationDocumentsDirectory();
    final imagesDir = Directory(join(docsDir.path, 'images'));
    if (!imagesDir.existsSync()) {
      imagesDir.createSync(recursive: true);
    }

    if (normalize(sourceFile.parent.path) == normalize(imagesDir.path)) {
      return sourceFile.path;
    }

    final rawName = basename(sourcePath);
    final safeName = rawName.isEmpty
        ? 'image_${DateTime.now().microsecondsSinceEpoch}.jpg'
        : rawName;
    var destFile = File(join(imagesDir.path, safeName));

    if (destFile.existsSync()) {
      final sourceBytes = await sourceFile.readAsBytes();
      final destBytes = await destFile.readAsBytes();
      if (_bytesEqual(sourceBytes, destBytes)) {
        return destFile.path;
      }
      final stem = basenameWithoutExtension(safeName);
      final ext = extension(safeName);
      do {
        _persistSequence++;
        destFile = File(
          join(
            imagesDir.path,
            '${stem}_${DateTime.now().microsecondsSinceEpoch}_$_persistSequence$ext',
          ),
        );
      } while (destFile.existsSync());
      await destFile.writeAsBytes(sourceBytes, flush: true);
      return destFile.path;
    }

    final copied = await sourceFile.copy(destFile.path);
    return copied.path;
  }

  /// Converts a `file://` URI or local path string (with optional query/fragment)
  /// into a filesystem path on POSIX or Windows without mutating literal characters.
  static String normalizeLocalFilePath(String rawPathOrUri) {
    final trimmed = rawPathOrUri.trim();
    if (trimmed.isEmpty) return rawPathOrUri;

    final isFileUri = trimmed.toLowerCase().startsWith('file://');
    final directCandidate = _stripFileUriPrefix(trimmed);
    if (directCandidate.isNotEmpty && File(directCandidate).existsSync()) {
      return directCandidate;
    }
    if (isFileUri) {
      final decodedDirect = _tryDecodeFileUriPath(directCandidate);
      if (decodedDirect != directCandidate &&
          decodedDirect.isNotEmpty &&
          File(decodedDirect).existsSync()) {
        return decodedDirect;
      }
    }

    final clean = _stripOptionalQueryAndFragment(trimmed);
    if (!clean.toLowerCase().startsWith('file://')) return clean;

    final winStripped = _stripFileUriPrefix(clean);
    if (File(winStripped).existsSync()) {
      return winStripped;
    }
    final decodedClean = _tryDecodeFileUriPath(winStripped);
    if (decodedClean != winStripped && File(decodedClean).existsSync()) {
      return decodedClean;
    }

    final parsed = Uri.tryParse(clean);
    if (parsed != null && parsed.scheme == 'file') {
      try {
        final toPath = parsed.toFilePath();
        if (File(toPath).existsSync()) return toPath;
      } catch (_) {}
    }
    return decodedClean.isNotEmpty ? decodedClean : winStripped;
  }

  static String _stripFileUriPrefix(String value) {
    if (!value.toLowerCase().startsWith('file://')) return value;
    final stripped = value.substring(7);
    return (stripped.startsWith('/') &&
            stripped.length > 2 &&
            stripped[2] == ':')
        ? stripped.substring(1)
        : stripped;
  }

  static String _tryDecodeFileUriPath(String value) {
    if (!value.contains('%')) return value;
    try {
      return Uri.decodeComponent(value);
    } catch (_) {
      return value;
    }
  }

  static String _stripOptionalQueryAndFragment(String value) {
    return AttachmentUriResolver.parse(value).cleanUri;
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Returns the size of the SQLite database in bytes.
  static Future<int> getDatabaseSize() async {
    try {
      final documentsDirectory = await getApplicationDocumentsDirectory();
      final dbPath = join(documentsDirectory.path, 'quick_notes.db');
      final file = File(dbPath);
      if (await file.exists()) {
        return await file.length();
      }
    } catch (e) {
      // Ignored
    }
    return 0;
  }

  /// Runs the VACUUM command to compact the SQLite database.
  static Future<void> compactDatabase() async {
    try {
      final db = await DatabaseService.instance.database;
      await db.execute('VACUUM');
    } catch (e) {
      // Ignored
    }
  }

  /// Returns the size of the application's temporary cache directory in bytes.
  static Future<int> getCacheSize() async {
    try {
      final cacheDir = await getTemporaryDirectory();
      return await _getDirSize(cacheDir);
    } catch (e) {
      return 0;
    }
  }

  /// Clears the application's temporary cache directory.
  static Future<void> clearCache() async {
    try {
      final cacheDir = await getTemporaryDirectory();
      if (await cacheDir.exists()) {
        final entries = cacheDir.listSync(recursive: false);
        for (var entry in entries) {
          if (entry is File) {
            await entry.delete();
          } else if (entry is Directory) {
            await entry.delete(recursive: true);
          }
        }
      }
    } catch (e) {
      // Ignored
    }
  }

  /// Recursively calculates the size of a directory.
  static Future<int> _getDirSize(Directory dir) async {
    int size = 0;
    try {
      if (await dir.exists()) {
        await for (final entity in dir.list(recursive: true, followLinks: false)) {
          if (entity is File) {
            size += await entity.length();
          }
        }
      }
    } catch (e) {
      // Ignored
    }
    return size;
  }

  /// Helper to format bytes to a human-readable string (e.g. "2.4 MB")
  static String formatBytes(int bytes, {int decimals = 1}) {
    if (bytes <= 0) return "0 B";
    const suffixes = ["B", "KB", "MB", "GB", "TB"];
    var i = 0;
    double size = bytes.toDouble();
    while (size >= 1024 && i < suffixes.length - 1) {
      size /= 1024;
      i++;
    }
    return '${size.toStringAsFixed(decimals)} ${suffixes[i]}';
  }

  static String _pathComparisonKey(String filePath) {
    final normalized = normalize(filePath);
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  /// Extracts canonical file paths located inside `<docsDirPath>/images/`
  /// referenced by [noteRows] via either JSON `attachments` or Markdown images.
  static Future<Set<String>> extractManagedImagePathsFromNoteRows(
    Iterable<Map<String, dynamic>> noteRows, {
    Directory? customDocumentsDir,
  }) async {
    String docsDirPath;
    if (customDocumentsDir != null) {
      docsDirPath = customDocumentsDir.path;
    } else {
      try {
        docsDirPath = (await getApplicationDocumentsDirectory()).path;
      } catch (_) {
        return <String>{};
      }
    }

    final imagesDir = normalize(join(docsDirPath, 'images'));
    final imagesDirKey = _pathComparisonKey(imagesDir);
    final resultByKey = <String, String>{};

    void recordIfManaged(String rawUri) {
      final trimmed = rawUri.trim();
      if (trimmed.isEmpty) return;

      final parsed = AttachmentUriResolver.parse(trimmed);
      if (parsed.isRemote || parsed.isFlutterAsset) return;

      final candidates = <String>[
        AttachmentUriResolver.resolveLocalPathSync(
          trimmed,
          docsDirPath: docsDirPath,
        ),
        if (parsed.needsDocsDir && parsed.filename.isNotEmpty)
          ...AttachmentUriResolver.candidatePathsForAttachment(
            docsDirPath,
            parsed.filename,
            includeDecodedCandidates: true,
          ),
      ];

      for (final candidate in candidates) {
        if (candidate.trim().isEmpty) continue;
        final normalized = normalize(candidate);
        final key = _pathComparisonKey(normalized);
        final parentKey = _pathComparisonKey(dirname(normalized));
        if (parentKey == imagesDirKey || isWithin(imagesDirKey, key)) {
          resultByKey.putIfAbsent(key, () => normalized);
        }
      }
    }

    for (final row in noteRows) {
      final rawContent = row['content'] as String? ?? '';
      if (rawContent.isNotEmpty) {
        var effectiveContent = rawContent;
        final isLocked = (row['isLocked'] as int? ?? 0) == 1;
        if (isLocked) {
          try {
            effectiveContent = await VaultService.instance.decryptText(rawContent);
          } catch (_) {
            effectiveContent = rawContent;
          }
        }
        for (final match
            in AttachmentUriResolver.findMarkdownImages(effectiveContent)) {
          recordIfManaged(match.destination);
        }
      }

      final rawAttachments = row['attachments'];
      List<dynamic> decodedList = const [];
      if (rawAttachments is String && rawAttachments.trim().isNotEmpty) {
        try {
          final decoded = jsonDecode(rawAttachments);
          if (decoded is List) {
            decodedList = decoded;
          }
        } catch (_) {}
      } else if (rawAttachments is List) {
        decodedList = rawAttachments;
      }

      for (final entry in decodedList) {
        if (entry is Map) {
          final pathStr = entry['path'] as String? ?? '';
          if (pathStr.isNotEmpty) recordIfManaged(pathStr);
          final urlStr = entry['url'] as String? ?? '';
          if (urlStr.isNotEmpty) recordIfManaged(urlStr);
        }
      }
    }

    return resultByKey.values.toSet();
  }

  /// Deletes physical files in [candidatePaths] only when no entry in
  /// [retainedPaths] still references them.
  static Future<void> deleteUnreferencedAttachmentFiles({
    required Set<String> candidatePaths,
    required Set<String> retainedPaths,
  }) async {
    if (candidatePaths.isEmpty) return;
    final retainedKeys = retainedPaths.map(_pathComparisonKey).toSet();
    final seenKeys = <String>{};

    for (final candidate in candidatePaths) {
      final key = _pathComparisonKey(candidate);
      if (!seenKeys.add(key)) continue;
      if (retainedKeys.contains(key)) continue;

      try {
        final file = File(candidate);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {
        // Non-fatal: continue cleaning remaining unreferenced files.
      }
    }
  }
}
