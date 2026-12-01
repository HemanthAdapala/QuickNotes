import 'dart:convert';
import 'backup_format.dart';
import 'backup_integrity.dart';

/// Identity metadata included in the backup manifest to enforce identity isolation rules.
class BackupManifestIdentity {
  final String provider;
  final String providerUserIdHash;
  final String? email;

  BackupManifestIdentity({
    required this.provider,
    required this.providerUserIdHash,
    this.email,
  });

  Map<String, dynamic> toMap() {
    return {
      'email': email,
      'provider': provider,
      'providerUserIdHash': providerUserIdHash,
    };
  }

  factory BackupManifestIdentity.fromMap(Map<String, dynamic> map) {
    return BackupManifestIdentity(
      provider: map['provider'] as String? ?? 'offline',
      providerUserIdHash: map['providerUserIdHash'] as String? ?? '',
      email: map['email'] as String?,
    );
  }
}

/// Content entity counts summary stored in the backup manifest.
class BackupContentCounts {
  final int folders;
  final int notes;
  final int tasks;
  final int attachments;

  BackupContentCounts({
    required this.folders,
    required this.notes,
    required this.tasks,
    required this.attachments,
  });

  Map<String, dynamic> toMap() {
    return {
      'attachments': attachments,
      'folders': folders,
      'notes': notes,
      'tasks': tasks,
    };
  }

  factory BackupContentCounts.fromMap(Map<String, dynamic> map) {
    return BackupContentCounts(
      folders: (map['folders'] as num?)?.toInt() ?? 0,
      notes: (map['notes'] as num?)?.toInt() ?? 0,
      tasks: (map['tasks'] as num?)?.toInt() ?? 0,
      attachments: (map['attachments'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Format V1 Manifest Model representing metadata, identity context, content counts,
/// and SHA-256 checksum maps.
class BackupManifest {
  final int formatVersion;
  final String backupId;
  final DateTime createdAt;
  final String appVersion;
  final int databaseSchemaVersion;
  final String? hashAlgorithm;
  final BackupManifestIdentity identity;
  final BackupContentCounts contents;
  final Map<String, String> checksums;

  BackupManifest({
    this.formatVersion = BackupFormat.formatVersion,
    required this.backupId,
    required this.createdAt,
    this.appVersion = BackupFormat.defaultAppVersion,
    this.databaseSchemaVersion = BackupFormat.databaseSchemaVersion,
    this.hashAlgorithm = BackupFormat.standardHashAlgorithm,
    required this.identity,
    required this.contents,
    required this.checksums,
  });

  /// Whether this manifest predates P0-4 (no explicit `'hashAlgorithm'` key).
  bool get isLegacyHashFormat => hashAlgorithm == null;

  /// Whether this manifest uses standards-compliant SHA-256 (`'sha256'`).
  bool get isStandardSha256 =>
      hashAlgorithm == BackupFormat.standardHashAlgorithm;

  /// Computes the deterministic SHA-256 checksum of this manifest file itself.
  ///
  /// Self-Checksum Rule:
  /// 1. Takes map representation of manifest.
  /// 2. Copies checksums map WITHOUT the 'manifest' key.
  /// 3. Canonicalizes JSON keys alphabetically and encodes to UTF-8 string.
  /// 4. Returns standard SHA-256 digest (or legacy pre-P0-4 digest strictly when
  ///    verifying an existing pre-P0-4 manifest where [isLegacyHashFormat] is true).
  String computeManifestChecksum() {
    final map = toMap();
    final checksumsMap = Map<String, dynamic>.from(map['checksums'] as Map);
    checksumsMap.remove('manifest');
    map['checksums'] = checksumsMap;

    final canonicalJson = BackupIntegrity.encodeDeterministicJson(map);
    return isLegacyHashFormat
        ? BackupIntegrity.legacyPreP04Sha256String(canonicalJson)
        : BackupIntegrity.sha256String(canonicalJson);
  }

  /// Converts manifest to a deterministic JSON map with sorted keys.
  Map<String, dynamic> toMap() {
    return {
      'appVersion': appVersion,
      'backupId': backupId,
      'checksums': Map<String, String>.from(checksums),
      'contents': contents.toMap(),
      'createdAt': createdAt.toUtc().toIso8601String(),
      'databaseSchemaVersion': databaseSchemaVersion,
      'formatVersion': formatVersion,
      if (hashAlgorithm != null) 'hashAlgorithm': hashAlgorithm,
      'identity': identity.toMap(),
    };
  }

  /// Encodes manifest map to a deterministic JSON string.
  String toJsonString() {
    return BackupIntegrity.encodeDeterministicJson(toMap());
  }

  factory BackupManifest.fromMap(Map<String, dynamic> map) {
    final rawChecksums = map['checksums'];
    final checksums = <String, String>{};
    if (rawChecksums is Map) {
      rawChecksums.forEach((key, value) {
        checksums[key.toString()] = value?.toString() ?? '';
      });
    }

    final hasHashAlgKey = map.containsKey('hashAlgorithm');
    final String? parsedHashAlgorithm;
    if (!hasHashAlgKey) {
      parsedHashAlgorithm = null;
    } else {
      final rawAlg = map['hashAlgorithm'];
      if (rawAlg is String && rawAlg.isNotEmpty) {
        parsedHashAlgorithm = rawAlg;
      } else {
        // Key present with null, empty, or non-string -> explicitly invalid, NEVER legacy.
        parsedHashAlgorithm = rawAlg is String ? '' : '__invalid__:$rawAlg';
      }
    }

    return BackupManifest(
      formatVersion:
          (map['formatVersion'] as num?)?.toInt() ?? BackupFormat.formatVersion,
      backupId: map['backupId'] as String,
      createdAt: DateTime.parse(map['createdAt'] as String),
      appVersion:
          map['appVersion'] as String? ?? BackupFormat.defaultAppVersion,
      databaseSchemaVersion: (map['databaseSchemaVersion'] as num?)?.toInt() ??
          BackupFormat.databaseSchemaVersion,
      hashAlgorithm: parsedHashAlgorithm,
      identity: BackupManifestIdentity.fromMap(
          map['identity'] as Map<String, dynamic>? ?? {}),
      contents: BackupContentCounts.fromMap(
          map['contents'] as Map<String, dynamic>? ?? {}),
      checksums: checksums,
    );
  }

  factory BackupManifest.fromJsonString(String jsonStr) {
    final Map<String, dynamic> map = jsonDecode(jsonStr);
    return BackupManifest.fromMap(map);
  }
}
