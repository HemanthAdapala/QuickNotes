import 'dart:io';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'backup/attachment_uri_resolver.dart';
import 'database_service.dart';

class StorageService {
  static int _persistSequence = 0;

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
}
