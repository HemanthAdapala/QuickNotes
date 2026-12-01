import 'dart:convert';
import 'auto_backup_frequency.dart';

/// AutoBackupStatus — Strongly typed status lifecycle for automated backup executions.
enum AutoBackupStatus {
  idle,
  scheduled,
  inProgress,
  success,
  failed,
  reauthRequired;

  /// Serializes status to a stable string.
  String toValue() {
    switch (this) {
      case AutoBackupStatus.idle:
        return 'idle';
      case AutoBackupStatus.scheduled:
        return 'scheduled';
      case AutoBackupStatus.inProgress:
        return 'in_progress';
      case AutoBackupStatus.success:
        return 'success';
      case AutoBackupStatus.failed:
        return 'failed';
      case AutoBackupStatus.reauthRequired:
        return 'reauth_required';
    }
  }

  /// Deserializes a status string, safely defaulting to [AutoBackupStatus.idle].
  static AutoBackupStatus fromValue(String? value) {
    if (value == null || value.trim().isEmpty) {
      return AutoBackupStatus.idle;
    }

    switch (value.trim().toLowerCase()) {
      case 'scheduled':
        return AutoBackupStatus.scheduled;
      case 'in_progress':
      case 'inprogress':
        return AutoBackupStatus.inProgress;
      case 'success':
        return AutoBackupStatus.success;
      case 'failed':
        return AutoBackupStatus.failed;
      case 'reauth_required':
      case 'reauthrequired':
        return AutoBackupStatus.reauthRequired;
      case 'idle':
      default:
        return AutoBackupStatus.idle;
    }
  }

  /// User-friendly label for UI presentation.
  String get label {
    switch (this) {
      case AutoBackupStatus.idle:
        return 'Idle';
      case AutoBackupStatus.scheduled:
        return 'Scheduled';
      case AutoBackupStatus.inProgress:
        return 'In Progress';
      case AutoBackupStatus.success:
        return 'Success';
      case AutoBackupStatus.failed:
        return 'Failed';
      case AutoBackupStatus.reauthRequired:
        return 'Re-authentication Required';
    }
  }
}

/// AutoBackupConfig — Immutable domain model representing user-scoped Auto Backup configuration.
///
/// Invariants:
/// - Scoped to an explicit canonical `userId`.
/// - Never serializes authentication tokens, refresh tokens, passwords, or secrets.
/// - Backup destination is NOT an editable user preference; it is derived at execution time
///   from SessionManager (Offline -> Local, Google -> Google Drive).
/// - Enabled state is derived from [frequency] != [AutoBackupFrequency.off].
class AutoBackupConfig {
  final String userId;
  final AutoBackupFrequency frequency;
  final DateTime? enabledAt;
  final DateTime? lastAttemptedAt;
  final DateTime? lastSuccessfulAt;
  final AutoBackupStatus status;
  final String? lastFailureReason;
  final String? lastSuccessfulBackupFilename;

  const AutoBackupConfig({
    required this.userId,
    this.frequency = AutoBackupFrequency.off,
    this.enabledAt,
    this.lastAttemptedAt,
    this.lastSuccessfulAt,
    this.status = AutoBackupStatus.idle,
    this.lastFailureReason,
    this.lastSuccessfulBackupFilename,
  });

  /// Factory for a new user's default configuration.
  factory AutoBackupConfig.initial(String userId) {
    return AutoBackupConfig(
      userId: userId,
      frequency: AutoBackupFrequency.off,
      enabledAt: null,
      lastAttemptedAt: null,
      lastSuccessfulAt: null,
      status: AutoBackupStatus.idle,
      lastFailureReason: null,
      lastSuccessfulBackupFilename: null,
    );
  }

  /// Derived enabled state (true when frequency is not off).
  bool get isEnabled => frequency.isEnabled;

  /// Sanitizes raw error strings to prevent leaking filesystem paths or credentials.
  static String? sanitizeFailureReason(String? raw) {
    if (raw == null) return null;
    var sanitized = raw.trim();
    if (sanitized.isEmpty) return null;

    // Strip Exception: or Error: prefixes
    if (sanitized.startsWith('Exception:')) {
      sanitized = sanitized.replaceFirst('Exception:', '').trim();
    }
    if (sanitized.startsWith('Error:')) {
      sanitized = sanitized.replaceFirst('Error:', '').trim();
    }

    // Mask file paths (both POSIX and Windows styles)
    sanitized = sanitized.replaceAll(RegExp(r'(/[\w\.\-]+)+'), '[path]');
    sanitized = sanitized.replaceAll(RegExp(r'([a-zA-Z]:\\[\w\.\-\\]+)'), '[path]');

    // Strip credential/token keywords
    final lower = sanitized.toLowerCase();
    if (lower.contains('bearer') ||
        lower.contains('token') ||
        lower.contains('secret') ||
        lower.contains('credential')) {
      return 'Authentication error occurred. Please reconnect your account.';
    }

    // Cap maximum length
    if (sanitized.length > 250) {
      sanitized = '${sanitized.substring(0, 247)}...';
    }

    return sanitized;
  }

  /// Returns a copy of this configuration with the given fields replaced.
  AutoBackupConfig copyWith({
    String? userId,
    AutoBackupFrequency? frequency,
    DateTime? enabledAt,
    bool clearEnabledAt = false,
    DateTime? lastAttemptedAt,
    bool clearLastAttemptedAt = false,
    DateTime? lastSuccessfulAt,
    bool clearLastSuccessfulAt = false,
    AutoBackupStatus? status,
    String? lastFailureReason,
    bool clearLastFailureReason = false,
    String? lastSuccessfulBackupFilename,
    bool clearLastSuccessfulBackupFilename = false,
  }) {
    return AutoBackupConfig(
      userId: userId ?? this.userId,
      frequency: frequency ?? this.frequency,
      enabledAt: clearEnabledAt ? null : (enabledAt ?? this.enabledAt),
      lastAttemptedAt:
          clearLastAttemptedAt ? null : (lastAttemptedAt ?? this.lastAttemptedAt),
      lastSuccessfulAt:
          clearLastSuccessfulAt ? null : (lastSuccessfulAt ?? this.lastSuccessfulAt),
      status: status ?? this.status,
      lastFailureReason: clearLastFailureReason
          ? null
          : (lastFailureReason != null
              ? sanitizeFailureReason(lastFailureReason)
              : this.lastFailureReason),
      lastSuccessfulBackupFilename: clearLastSuccessfulBackupFilename
          ? null
          : (lastSuccessfulBackupFilename ?? this.lastSuccessfulBackupFilename),
    );
  }

  /// Serializes this configuration to a JSON map.
  Map<String, dynamic> toJson() {
    return {
      'userId': userId,
      'frequency': frequency.toValue(),
      'isEnabled': isEnabled,
      'enabledAt': enabledAt?.toUtc().toIso8601String(),
      'lastAttemptedAt': lastAttemptedAt?.toUtc().toIso8601String(),
      'lastSuccessfulAt': lastSuccessfulAt?.toUtc().toIso8601String(),
      'status': status.toValue(),
      'lastFailureReason': lastFailureReason,
      'lastSuccessfulBackupFilename': lastSuccessfulBackupFilename,
    };
  }

  /// Encodes this configuration to a JSON string.
  String toJsonString() => jsonEncode(toJson());

  /// Deserializes an [AutoBackupConfig] from a JSON map with null-safe fallbacks.
  factory AutoBackupConfig.fromJson(Map<String, dynamic> json) {
    final rawUserId = (json['userId'] as String?)?.trim() ?? '';
    final rawFreq = json['frequency'] as String?;
    final frequency = AutoBackupFrequencyExtension.fromValue(rawFreq);

    DateTime? parseDateTime(dynamic raw) {
      if (raw == null) return null;
      if (raw is String && raw.trim().isNotEmpty) {
        return DateTime.tryParse(raw.trim())?.toUtc();
      }
      return null;
    }

    final rawStatus = json['status'] as String?;
    final status = AutoBackupStatus.fromValue(rawStatus);

    return AutoBackupConfig(
      userId: rawUserId,
      frequency: frequency,
      enabledAt: parseDateTime(json['enabledAt']),
      lastAttemptedAt: parseDateTime(json['lastAttemptedAt']),
      lastSuccessfulAt: parseDateTime(json['lastSuccessfulAt']),
      status: status,
      lastFailureReason:
          sanitizeFailureReason(json['lastFailureReason'] as String?),
      lastSuccessfulBackupFilename:
          json['lastSuccessfulBackupFilename'] as String?,
    );
  }

  /// Deserializes an [AutoBackupConfig] from a JSON string.
  factory AutoBackupConfig.fromJsonString(String jsonStr) {
    final Map<String, dynamic> map = jsonDecode(jsonStr);
    return AutoBackupConfig.fromJson(map);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AutoBackupConfig &&
          runtimeType == other.runtimeType &&
          userId == other.userId &&
          frequency == other.frequency &&
          enabledAt == other.enabledAt &&
          lastAttemptedAt == other.lastAttemptedAt &&
          lastSuccessfulAt == other.lastSuccessfulAt &&
          status == other.status &&
          lastFailureReason == other.lastFailureReason &&
          lastSuccessfulBackupFilename == other.lastSuccessfulBackupFilename;

  @override
  int get hashCode =>
      userId.hashCode ^
      frequency.hashCode ^
      enabledAt.hashCode ^
      lastAttemptedAt.hashCode ^
      lastSuccessfulAt.hashCode ^
      status.hashCode ^
      lastFailureReason.hashCode ^
      lastSuccessfulBackupFilename.hashCode;

  @override
  String toString() {
    return 'AutoBackupConfig(userId: $userId, frequency: ${frequency.name}, enabled: $isEnabled, status: ${status.name}, lastSuccessfulAt: $lastSuccessfulAt)';
  }
}

