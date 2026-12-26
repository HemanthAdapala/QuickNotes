import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'backup_format.dart';

/// Balanced Markdown image match produced by [AttachmentUriResolver.findMarkdownImages].
class MarkdownImageMatch {
  final int start;
  final int end;
  final String alt;
  final String destination;

  const MarkdownImageMatch({
    required this.start,
    required this.end,
    required this.alt,
    required this.destination,
  });
}

/// Structured representation of a parsed attachment, markdown image, or local path URI.
class ParsedAttachmentUri {
  final String rawUri;
  final bool isRemote;
  final bool isFlutterAsset;
  final bool isAttachmentScheme;
  final bool isLocalFile;
  final bool isRelativeLocalPath;
  final String cleanUri;
  final String assetPath;
  final String relativePath;
  final String filename;
  final String? query;
  final String? fragment;
  final Map<String, String> queryParameters;

  const ParsedAttachmentUri({
    required this.rawUri,
    required this.isRemote,
    required this.isFlutterAsset,
    required this.isAttachmentScheme,
    required this.isLocalFile,
    required this.isRelativeLocalPath,
    required this.cleanUri,
    required this.assetPath,
    required this.relativePath,
    required this.filename,
    this.query,
    this.fragment,
    this.queryParameters = const {},
  });

  double? get width => double.tryParse(queryParameters['width'] ?? '');

  double? get height => double.tryParse(queryParameters['height'] ?? '');

  bool get needsDocsDir => isAttachmentScheme || isRelativeLocalPath;
}

/// Canonical parser and filesystem resolver for all attachment and image URIs across QuickNotes.
///
/// Handles:
/// - `attachment://<filename>` (including spaces, Unicode, `?query`, `#fragment`,
///   percent-encoding, and legacy `images/`, `attachments/`, `./`, triple-slash,
///   or backslash-separated forms)
/// - `file://...` URIs (encoded or unencoded spaces/Unicode, Windows `/C:` and UNC forms)
/// - Raw POSIX/Windows local paths with optional `?query` or `#fragment`
/// - Remote (`http://`, `https://`, `data:`, `blob:`) and Flutter asset references
class AttachmentUriResolver {
  AttachmentUriResolver._();

  static const Set<String> _layoutQueryKeys = {'width', 'height'};

  static String? _cachedDocsDirPath;
  static String? _customDocsDirPath;
  static Future<String?>? _inFlightInit;

  /// Overrides the application documents directory (intended for unit/widget tests).
  @visibleForTesting
  static void setCustomDocumentsDir(String? path) {
    _customDocsDirPath = path;
  }

  /// Clears all cached document directory paths (intended for unit/widget tests).
  @visibleForTesting
  static void resetCacheForTest() {
    _customDocsDirPath = null;
    _cachedDocsDirPath = null;
    _inFlightInit = null;
  }

  /// Records a known runtime application documents directory path if not overridden by tests.
  static void setResolvedDocumentsDir(String path) {
    if (path.isNotEmpty) {
      _cachedDocsDirPath = path;
    }
  }

  /// Returns the currently known documents directory path synchronously, or `null` if unavailable.
  static String? get cachedDocsDirPath {
    if (_customDocsDirPath != null) return _customDocsDirPath;
    final cached = _cachedDocsDirPath;
    if (cached == null || cached.isEmpty) return null;
    if (!Directory(cached).existsSync()) {
      _cachedDocsDirPath = null;
      return null;
    }
    return cached;
  }

  /// Warms the documents directory cache asynchronously so synchronous renderers can resolve `attachment://`.
  static Future<String?> ensureInitialized({Directory? customDocumentsDir}) {
    if (customDocumentsDir != null) {
      return Future.value(customDocumentsDir.path);
    }
    final existing = cachedDocsDirPath;
    if (existing != null) {
      return Future.value(existing);
    }
    if (_inFlightInit != null) {
      return _inFlightInit!;
    }
    final future = () async {
      try {
        final dir = await getApplicationDocumentsDirectory();
        _cachedDocsDirPath = dir.path;
        return dir.path;
      } catch (_) {
        return null;
      } finally {
        _inFlightInit = null;
      }
    }();
    _inFlightInit = future;
    return future;
  }

  /// Returns `true` when [rawUri] requires an initialized documents directory that isn't cached yet.
  static bool requiresAsyncDocsDir(String rawUri) {
    if (cachedDocsDirPath != null) return false;
    return parse(rawUri).needsDocsDir;
  }

  /// Parses [rawUri] into its scheme, clean target path/URI, filename, query map, and fragment.
  static ParsedAttachmentUri parse(String rawUri) {
    final trimmed = rawUri.trim();
    if (trimmed.isEmpty) {
      return ParsedAttachmentUri(
        rawUri: rawUri,
        isRemote: false,
        isFlutterAsset: false,
        isAttachmentScheme: false,
        isLocalFile: true,
        isRelativeLocalPath: false,
        cleanUri: '',
        assetPath: '',
        relativePath: '',
        filename: '',
      );
    }

    final lower = trimmed.toLowerCase();

    if (lower.startsWith('data:') || lower.startsWith('blob:')) {
      return ParsedAttachmentUri(
        rawUri: rawUri,
        isRemote: true,
        isFlutterAsset: false,
        isAttachmentScheme: false,
        isLocalFile: false,
        isRelativeLocalPath: false,
        cleanUri: trimmed,
        assetPath: '',
        relativePath: '',
        filename: '',
      );
    }

    final parts = _splitBaseQueryFragment(trimmed);
    final queryParams = _parseQueryParameters(parts.query);

    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      final nonLayoutParams = Map<String, String>.from(queryParams)
        ..removeWhere((key, _) => _layoutQueryKeys.contains(key));
      final cleanRemoteUri = nonLayoutParams.isEmpty
          ? parts.base
          : '${parts.base}?${Uri(queryParameters: nonLayoutParams).query}';
      return ParsedAttachmentUri(
        rawUri: rawUri,
        isRemote: true,
        isFlutterAsset: false,
        isAttachmentScheme: false,
        isLocalFile: false,
        isRelativeLocalPath: false,
        cleanUri: cleanRemoteUri,
        assetPath: '',
        relativePath: '',
        filename: _extractBasename(_tryDecodeSegment(parts.base)),
        query: parts.query,
        fragment: parts.fragment,
        queryParameters: queryParams,
      );
    }

    if (lower.startsWith('assets/') || lower.startsWith('asset://')) {
      final assetPath = lower.startsWith('asset://')
          ? parts.base.substring('asset://'.length)
          : parts.base;
      return ParsedAttachmentUri(
        rawUri: rawUri,
        isRemote: false,
        isFlutterAsset: true,
        isAttachmentScheme: false,
        isLocalFile: false,
        isRelativeLocalPath: false,
        cleanUri: parts.base,
        assetPath: assetPath,
        relativePath: assetPath,
        filename: _extractBasename(assetPath),
        query: parts.query,
        fragment: parts.fragment,
        queryParameters: queryParams,
      );
    }

    if (lower.startsWith(BackupFormat.attachmentSchemePrefix)) {
      final rawAfterScheme =
          parts.base.substring(BackupFormat.attachmentSchemePrefix.length);
      final sanitizedRel = _sanitizeRelativeAttachmentPath(rawAfterScheme);
      final basename = _extractBasename(sanitizedRel);
      return ParsedAttachmentUri(
        rawUri: rawUri,
        isRemote: false,
        isFlutterAsset: false,
        isAttachmentScheme: true,
        isLocalFile: true,
        isRelativeLocalPath: false,
        cleanUri: parts.base,
        assetPath: '',
        relativePath: sanitizedRel,
        filename: basename,
        query: parts.query,
        fragment: parts.fragment,
        queryParameters: queryParams,
      );
    }

    // Local file (`file://...` or raw POSIX/Windows/relative path).
    final strippedPath = _stripFileSchemeAndWindowsPrefix(parts.base);
    final isRelative = !_isAbsoluteOsPath(strippedPath) &&
        !lower.startsWith('file://');
    final decodedBase = _tryDecodePathSegments(strippedPath);

    return ParsedAttachmentUri(
      rawUri: rawUri,
      isRemote: false,
      isFlutterAsset: false,
      isAttachmentScheme: false,
      isLocalFile: true,
      isRelativeLocalPath: isRelative,
      cleanUri: parts.base,
      assetPath: '',
      relativePath: isRelative ? _sanitizeRelativeAttachmentPath(strippedPath) : '',
      filename: _extractBasename(decodedBase.isNotEmpty ? decodedBase : strippedPath),
      query: parts.query,
      fragment: parts.fragment,
      queryParameters: queryParams,
    );
  }

  /// Extracts a clean, decoded attachment filename without `file://`, `attachment://`,
  /// directory prefixes, `?query`, or `#fragment`.
  static String extractCleanFilename(String rawUri) {
    final parsed = parse(rawUri);
    if (!parsed.isLocalFile) return '';
    return _tryDecodeSegment(parsed.filename);
  }

  /// Ordered candidate local file paths for an attachment name or relative path inside [docsDirPath].
  ///
  /// When [includeDecodedCandidates] is `true` (default), also probes percent-decoded and
  /// percent-encoded variants for restored UI compatibility. Pass `false` when matching exact
  /// unencoded filenames on disk.
  static List<String> candidatePathsForAttachment(
    String docsDirPath,
    String rawOrFilename, {
    bool includeDecodedCandidates = true,
  }) {
    final candidates = <String>{};
    final trimmed = rawOrFilename.trim();
    if (trimmed.isEmpty) return const [];

    final parsed = parse(trimmed);
    final relRaw = parsed.isAttachmentScheme || parsed.relativePath.isNotEmpty
        ? parsed.relativePath
        : _sanitizeRelativeAttachmentPath(parsed.cleanUri);
    final relDecoded =
        includeDecodedCandidates ? _tryDecodePathSegments(relRaw) : relRaw;

    final baseRaw = _extractBasename(relRaw);
    final baseDecoded =
        includeDecodedCandidates ? _tryDecodeSegment(baseRaw) : baseRaw;

    void addStandardDirsForName(String name) {
      if (name.isEmpty) return;
      if (name.contains('..') || name.contains('/') || name.contains('\\')) {
        return;
      }
      if (isAudioAttachmentPath(name)) {
        candidates.add(p.join(docsDirPath, 'audio', name));
      }
      candidates.add(p.join(docsDirPath, 'images', name));
      candidates.add(p.join(docsDirPath, name));
      candidates.add(p.join(docsDirPath, 'attachments', name));
    }

    // Standard canonical locations first: <docs>/images/<name>, <docs>/<name>, <docs>/attachments/<name>
    addStandardDirsForName(baseDecoded);
    addStandardDirsForName(baseRaw);

    // Percent-encoded filename fallback for legacy archives whose ZIP entry names contain %20/UTF-8 encoding
    if (includeDecodedCandidates && baseDecoded.isNotEmpty) {
      if (baseDecoded.contains(' ')) {
        addStandardDirsForName(baseDecoded.replaceAll(' ', '%20'));
      }
      final fullEncoded = Uri.encodeComponent(baseDecoded);
      if (fullEncoded != baseDecoded && fullEncoded != baseRaw) {
        addStandardDirsForName(fullEncoded);
      }
    }

    // Multi-segment legacy relative paths (e.g. attachment://sub/folder/img.png or legacy/images/img.png)
    if (relDecoded.contains('/')) {
      candidates.add(p.joinAll([docsDirPath, ...relDecoded.split('/')]));
      if (relDecoded.startsWith('images/')) {
        final sub = relDecoded.substring('images/'.length);
        if (sub.isNotEmpty) {
          candidates.add(p.joinAll([docsDirPath, 'images', ...sub.split('/')]));
        }
      } else if (relDecoded.startsWith('audio/')) {
        final sub = relDecoded.substring('audio/'.length);
        if (sub.isNotEmpty) {
          candidates.add(p.joinAll([docsDirPath, 'audio', ...sub.split('/')]));
        }
      }
    }
    if (relRaw.contains('/')) {
      candidates.add(p.joinAll([docsDirPath, ...relRaw.split('/')]));
    }

    // Fallback when a filename literally contains '#' on disk (e.g. photo#1.png)
    if (parsed.fragment != null && parsed.isAttachmentScheme) {
      final beforeQ = _stripQueryOnly(
        trimmed.substring(BackupFormat.attachmentSchemePrefix.length),
      );
      final literalHashRel = _sanitizeRelativeAttachmentPath(beforeQ);
      final literalHashName = _tryDecodeSegment(_extractBasename(literalHashRel));
      addStandardDirsForName(literalHashName);
      addStandardDirsForName(_extractBasename(literalHashRel));
    }

    return candidates.toList(growable: false);
  }

  /// Resolves [rawUri] synchronously into an OS filesystem path (or clean remote URL).
  ///
  /// For missing attachments, deterministically returns the canonical target path
  /// (never throwing) so callers trigger standard `errorBuilder` placeholders cleanly.
  static String resolveLocalPathSync(String rawUri, {String? docsDirPath}) {
    final parsed = parse(rawUri);
    if (!parsed.isLocalFile) {
      return parsed.isFlutterAsset ? parsed.assetPath : parsed.cleanUri;
    }
    if (parsed.cleanUri.isEmpty) return '';

    final effectiveDocsDir = docsDirPath ?? cachedDocsDirPath;

    if (parsed.isAttachmentScheme) {
      if (effectiveDocsDir == null || effectiveDocsDir.isEmpty) {
        final fallbackName = _tryDecodeSegment(parsed.filename);
        if (fallbackName.isEmpty) return '';
        final folder = isAudioAttachmentPath(fallbackName) ? 'audio' : 'images';
        return p.join(folder, fallbackName);
      }
      final candidates = candidatePathsForAttachment(effectiveDocsDir, rawUri);
      if (candidates.isEmpty) return '';
      for (final candidate in candidates) {
        if (File(candidate).existsSync()) {
          return candidate;
        }
      }
      return candidates.first;
    }

    // Local `file://...` or raw POSIX/Windows/relative path
    final stripped = _stripFileSchemeAndWindowsPrefix(parsed.cleanUri);
    final decoded = _tryDecodePathSegments(stripped);
    final candidates = <String>{};
    candidates.add(stripped);
    if (decoded != stripped) {
      candidates.add(decoded);
    }

    // Literal '#' filename fallback for local file paths if '#' isn't a URI fragment on disk
    if (parsed.fragment != null) {
      final withoutQuery = _stripQueryOnly(rawUri.trim());
      final literalPath = _stripFileSchemeAndWindowsPrefix(withoutQuery);
      final literalDecoded = _tryDecodePathSegments(literalPath);
      candidates.add(literalPath);
      candidates.add(literalDecoded);
    }

    if (parsed.isRelativeLocalPath &&
        effectiveDocsDir != null &&
        effectiveDocsDir.isNotEmpty) {
      candidates.addAll(candidatePathsForAttachment(effectiveDocsDir, rawUri));
    }

    for (final candidate in candidates) {
      if (candidate.isNotEmpty && File(candidate).existsSync()) {
        return p.normalize(candidate);
      }
    }

    final fallback = decoded.isNotEmpty ? decoded : stripped;
    return fallback.isEmpty ? '' : p.normalize(fallback);
  }

  /// Asynchronously warms documents directory resolution if needed, then resolves [rawUri].
  static Future<String> resolveLocalPath(
    String rawUri, {
    String? docsDirPath,
  }) async {
    if (docsDirPath == null && requiresAsyncDocsDir(rawUri)) {
      await ensureInitialized();
    }
    return resolveLocalPathSync(rawUri, docsDirPath: docsDirPath);
  }

  /// Denormalizes a portable `attachment://...` reference back into a `file://` URI
  /// rooted in [targetDir], preserving optional `?query` and `#fragment` metadata.
  static String denormalizeAttachmentUri(String input, String targetDir) {
    final parsed = parse(input);
    if (!parsed.isAttachmentScheme) return input;

    final filename = _tryDecodeSegment(parsed.filename);
    if (filename.isEmpty) return input;

    final isWindowsPath =
        RegExp(r'^[A-Za-z]:[/\\]').hasMatch(targetDir) ||
        targetDir.startsWith(r'\\');
    final fullPath = isWindowsPath
        ? p.windows.join(targetDir, filename)
        : targetDir.startsWith('/')
            ? p.posix.join(targetDir, filename)
            : p.join(targetDir, filename);
    final fileUri = Uri.file(fullPath, windows: isWindowsPath).toString();

    final suffix = StringBuffer();
    if (parsed.query != null && parsed.query!.isNotEmpty) {
      suffix.write('?${parsed.query}');
    }
    if (parsed.fragment != null && parsed.fragment!.isNotEmpty) {
      suffix.write('#${parsed.fragment}');
    }
    return '$fileUri$suffix';
  }

  static const Set<String> _knownAudioExtensions = {
    '.m4a',
    '.mp3',
    '.wav',
    '.aac',
    '.ogg',
    '.flac',
    '.opus',
  };

  /// Returns `true` when [pathOrFilename] has a recognized audio attachment extension.
  static bool isAudioAttachmentPath(String pathOrFilename) {
    final clean = extractCleanFilename(pathOrFilename);
    final candidate = clean.isEmpty ? pathOrFilename.trim() : clean;
    final ext = p.extension(candidate).toLowerCase();
    return _knownAudioExtensions.contains(ext);
  }

  static const Set<String> _knownAttachmentExtensions = {
    '.png',
    '.jpg',
    '.jpeg',
    '.gif',
    '.webp',
    '.bmp',
    '.heic',
    '.heif',
    '.avif',
    '.tiff',
    '.tif',
    '.svg',
    '.ico',
    '.raw',
    '.dng',
    '.cr2',
    '.nef',
    '.pdf',
    '.txt',
    '.md',
    '.json',
    '.m4a',
    '.mp3',
    '.wav',
    '.aac',
    '.ogg',
    '.flac',
    '.opus',
    '.mp4',
    '.mov',
    '.mkv',
    '.webm',
    '.avi',
    '.3gp',
  };

  /// Matches a Markdown image (`![alt](destination)`) starting at [startIndex],
  /// supporting balanced `[]` inside alt text and balanced `()` inside filenames
  /// such as `(photo) 01.png` or `photo (1).png`.
  static MarkdownImageMatch? matchMarkdownImageAt(String input, int startIndex) {
    if (startIndex < 0 || startIndex + 4 > input.length) return null;
    if (input.codeUnitAt(startIndex) != 0x21 /* ! */ ||
        input.codeUnitAt(startIndex + 1) != 0x5B /* [ */) {
      return null;
    }

    var bracketDepth = 1;
    var closeBracket = -1;
    var i = startIndex + 2;
    while (i < input.length) {
      final c = input.codeUnitAt(i);
      if (c == 0x5C /* \ */ && i + 1 < input.length) {
        i += 2;
        continue;
      }
      if (c == 0x0A /* \n */ || c == 0x0D /* \r */) {
        return null;
      }
      if (c == 0x5B /* [ */) {
        bracketDepth++;
      } else if (c == 0x5D /* ] */) {
        bracketDepth--;
        if (bracketDepth == 0) {
          closeBracket = i;
          break;
        }
      }
      i++;
    }

    if (closeBracket == -1 ||
        closeBracket + 1 >= input.length ||
        input.codeUnitAt(closeBracket + 1) != 0x28 /* ( */) {
      return null;
    }

    var parenDepth = 1;
    var closeParen = -1;
    var j = closeBracket + 2;
    while (j < input.length) {
      final c = input.codeUnitAt(j);
      if (c == 0x0A /* \n */ || c == 0x0D /* \r */) {
        return null;
      }
      if (c == 0x28 /* ( */) {
        parenDepth++;
      } else if (c == 0x29 /* ) */) {
        parenDepth--;
        if (parenDepth == 0) {
          closeParen = j;
          break;
        }
      }
      j++;
    }

    if (closeParen == -1) return null;

    return MarkdownImageMatch(
      start: startIndex,
      end: closeParen + 1,
      alt: input.substring(startIndex + 2, closeBracket),
      destination: input.substring(closeBracket + 2, closeParen),
    );
  }

  /// Finds all Markdown images in [input] with balanced bracket and parenthesis scanning.
  static List<MarkdownImageMatch> findMarkdownImages(String input) {
    if (input.isEmpty) return const [];
    final matches = <MarkdownImageMatch>[];
    var i = 0;
    while (i < input.length - 3) {
      if (input.codeUnitAt(i) == 0x21 /* ! */ &&
          input.codeUnitAt(i + 1) == 0x5B /* [ */) {
        final match = matchMarkdownImageAt(input, i);
        if (match != null) {
          matches.add(match);
          i = match.end;
          continue;
        }
      }
      i++;
    }
    return matches;
  }

  /// Replaces every Markdown image in [input] while preserving balanced filenames.
  static String replaceMarkdownImages(
    String input,
    String Function(MarkdownImageMatch match) replace,
  ) {
    final matches = findMarkdownImages(input);
    if (matches.isEmpty) return input;
    final buffer = StringBuffer();
    var cursor = 0;
    for (final match in matches) {
      if (match.start > cursor) {
        buffer.write(input.substring(cursor, match.start));
      }
      buffer.write(replace(match));
      cursor = match.end;
    }
    if (cursor < input.length) {
      buffer.write(input.substring(cursor));
    }
    return buffer.toString();
  }

  /// Returns a [MarkdownImageMatch] iff the entire trimmed [input] is one Markdown image.
  static MarkdownImageMatch? matchExactMarkdownImage(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return null;
    final match = matchMarkdownImageAt(trimmed, 0);
    if (match != null && match.end == trimmed.length) {
      return match;
    }
    return null;
  }

  /// Decodes UTF-8 percent-encoded path segments while falling back to the raw value if invalid.
  static String decodeUriPathIfValid(String value) => _tryDecodePathSegments(value);

  /// Prepares raw QuickNotes Markdown for CommonMark preview rendering by encoding
  /// literal spaces in markdown image destinations so links parse cleanly.
  static String prepareMarkdownForCommonMarkPreview(String markdown) {
    if (markdown.isEmpty) return markdown;
    return replaceMarkdownImages(markdown, (match) {
      final url = match.destination;
      if (!url.contains(' ')) return markdown.substring(match.start, match.end);
      final encodedSpacesUrl = url.replaceAll(' ', '%20');
      return '![${match.alt}]($encodedSpacesUrl)';
    });
  }

  static _UriParts _splitRfc3986(String raw) {
    final hashIdx = raw.indexOf('#');
    final String? fragment;
    final String beforeHash;
    if (hashIdx != -1) {
      beforeHash = raw.substring(0, hashIdx);
      fragment = raw.substring(hashIdx + 1);
    } else {
      beforeHash = raw;
      fragment = null;
    }

    final qIdx = beforeHash.indexOf('?');
    final String base;
    final String? query;
    if (qIdx != -1) {
      base = beforeHash.substring(0, qIdx);
      query = beforeHash.substring(qIdx + 1);
    } else {
      base = beforeHash;
      query = null;
    }
    return _UriParts(base: base, query: query, fragment: fragment);
  }

  static bool _endsWithFilenameExtension(String segment) {
    final trimmed = segment.trim();
    if (trimmed.isEmpty) return false;
    final lastSlash = trimmed.lastIndexOf('/');
    final lastBackslash = trimmed.lastIndexOf('\\');
    final sepIdx = lastSlash > lastBackslash ? lastSlash : lastBackslash;
    final tail = sepIdx == -1 ? trimmed : trimmed.substring(sepIdx + 1);
    final dotIdx = tail.lastIndexOf('.');
    if (dotIdx <= 0 || dotIdx == tail.length - 1) return false;
    return _knownAttachmentExtensions.contains(tail.substring(dotIdx).toLowerCase());
  }

  static int _findQueryDelimiterIndex(String input) {
    var searchFrom = 0;
    while (searchFrom < input.length) {
      final qIdx = input.indexOf('?', searchFrom);
      if (qIdx == -1) return -1;
      final before = input.substring(0, qIdx);
      final after = input.substring(qIdx + 1);
      if (after.contains('/') || after.contains('\\')) {
        searchFrom = qIdx + 1;
        continue;
      }

      if (_endsWithFilenameExtension(before)) {
        return qIdx;
      }

      final nextQ = input.indexOf('?', qIdx + 1);
      final segmentAfterQ =
          nextQ == -1 ? after : input.substring(qIdx + 1, nextQ);
      if (_endsWithFilenameExtension(segmentAfterQ)) {
        // '?' is inside a filename such as "image?1.png" (or "image?1.png?width=300").
        searchFrom = qIdx + 1;
        continue;
      }

      if (after.contains('=') || after.isEmpty) {
        return qIdx;
      }

      searchFrom = qIdx + 1;
    }
    return -1;
  }

  static _UriParts _splitBaseQueryFragment(String raw) {
    final lower = raw.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      return _splitRfc3986(raw);
    }

    var working = raw;
    String? fragment;

    final lastHash = working.lastIndexOf('#');
    if (lastHash != -1) {
      final beforeHash = working.substring(0, lastHash);
      final afterHash = working.substring(lastHash + 1);
      final afterHasPathSep =
          afterHash.contains('/') || afterHash.contains('\\');
      if (!afterHasPathSep) {
        final beforeHasQuery = _findQueryDelimiterIndex(beforeHash) != -1;
        final beforeHasExt = _endsWithFilenameExtension(beforeHash);
        final qInAfter = afterHash.indexOf('?');
        final afterHashHead =
            qInAfter == -1 ? afterHash : afterHash.substring(0, qInAfter);
        final afterHasExt = _endsWithFilenameExtension(afterHashHead);
        if (beforeHasQuery || beforeHasExt || !afterHasExt) {
          fragment = afterHash;
          working = beforeHash;
        }
      }
    }

    final qIdx = _findQueryDelimiterIndex(working);
    final String base;
    final String? query;
    if (qIdx != -1) {
      base = working.substring(0, qIdx);
      query = working.substring(qIdx + 1);
    } else {
      base = working;
      query = null;
    }
    return _UriParts(base: base, query: query, fragment: fragment);
  }

  static String _stripQueryOnly(String raw) {
    final qIdx = raw.indexOf('?');
    return qIdx == -1 ? raw : raw.substring(0, qIdx);
  }

  static Map<String, String> _parseQueryParameters(String? query) {
    if (query == null || query.isEmpty) return const {};
    try {
      return Uri.splitQueryString(query, encoding: utf8);
    } catch (_) {
      final result = <String, String>{};
      for (final pair in query.split('&')) {
        if (pair.isEmpty) continue;
        final eqIdx = pair.indexOf('=');
        if (eqIdx == -1) {
          result[_tryDecodeSegment(pair)] = '';
        } else {
          final k = _tryDecodeSegment(pair.substring(0, eqIdx));
          final v = _tryDecodeSegment(pair.substring(eqIdx + 1));
          result[k] = v;
        }
      }
      return result;
    }
  }

  static String _sanitizeRelativeAttachmentPath(String rawAfterScheme) {
    var normalized = rawAfterScheme.replaceAll('\\', '/');
    while (normalized.startsWith('/')) {
      normalized = normalized.substring(1);
    }
    while (normalized.startsWith('./')) {
      normalized = normalized.substring(2);
    }
    final segments = normalized
        .split('/')
        .where((seg) => seg.isNotEmpty && seg != '.')
        .toList();
    if (segments.contains('..')) {
      final nonTraversal =
          segments.where((seg) => seg != '..').toList();
      return nonTraversal.isEmpty ? '' : nonTraversal.last;
    }
    return segments.join('/');
  }

  static String _stripFileSchemeAndWindowsPrefix(String path) {
    var result = path;
    if (result.toLowerCase().startsWith('file://')) {
      result = result.substring(7);
    }
    if (result.startsWith('/') &&
        result.length > 2 &&
        result[2] == ':') {
      result = result.substring(1);
    }
    return result;
  }

  static bool _isAbsoluteOsPath(String path) {
    if (path.startsWith('/')) return true;
    if (path.startsWith(r'\\')) return true;
    return RegExp(r'^[A-Za-z]:[/\\]').hasMatch(path);
  }

  static String _extractBasename(String path) {
    final parts = path
        .split(RegExp(r'[/\\]'))
        .where((seg) => seg.isNotEmpty)
        .toList();
    return parts.isEmpty ? '' : parts.last;
  }

  static String _tryDecodeSegment(String value) {
    if (!value.contains('%')) return value;
    try {
      return Uri.decodeComponent(value);
    } catch (_) {
      return value;
    }
  }

  static String _tryDecodePathSegments(String path) {
    if (!path.contains('%')) return path;
    if (path.contains('\\')) {
      return path.split('\\').map(_tryDecodePathSegments).join('\\');
    }
    return path.split('/').map(_tryDecodeSegment).join('/');
  }
}

class _UriParts {
  final String base;
  final String? query;
  final String? fragment;

  const _UriParts({
    required this.base,
    this.query,
    this.fragment,
  });
}
