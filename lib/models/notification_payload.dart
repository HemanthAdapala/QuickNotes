import 'dart:convert';
import 'notification_action.dart';
import 'notification_type.dart';

/// Strongly-typed, versioned notification payload model for future-proof payload decoding
class NotificationPayload {
  final int version;
  final NotificationType type;
  final String taskId;
  final String? noteId;
  final NotificationAction? action;
  final String? userId;
  final int? notificationId;

  const NotificationPayload({
    this.version = 1,
    this.type = NotificationType.task,
    required this.taskId,
    this.noteId,
    this.action,
    this.userId,
    this.notificationId,
  });

  factory NotificationPayload.note({
    int version = 1,
    required String noteId,
    required String userId,
    required int notificationId,
    NotificationAction? action,
  }) {
    return NotificationPayload(
      version: version,
      type: NotificationType.note,
      taskId: '',
      noteId: noteId,
      action: action,
      userId: userId,
      notificationId: notificationId,
    );
  }

  /// Effective note identifier for `NotificationType.note` payloads.
  String get targetNoteId =>
      (noteId != null && noteId!.isNotEmpty) ? noteId! : taskId;

  Map<String, dynamic> toJson() {
    return {
      'version': version,
      'type': type.toTypeString(),
      'taskId': taskId,
      if (noteId != null) 'noteId': noteId,
      if (action != null) 'action': action!.toActionString(),
      if (userId != null) 'userId': userId,
      if (notificationId != null) 'notificationId': notificationId,
    };
  }

  factory NotificationPayload.fromJson(Map<String, dynamic> json) {
    final parsedType = NotificationType.tryFromString(json['type'] as String?);
    if (parsedType == null) {
      throw FormatException('Unsupported notification type: ${json['type']}');
    }
    return NotificationPayload(
      version: (json['version'] as num?)?.toInt() ?? 1,
      type: parsedType,
      taskId: json['taskId'] as String? ?? '',
      noteId: json['noteId'] as String?,
      action: NotificationAction.fromString(json['action'] as String?),
      userId: json['userId'] as String?,
      notificationId: (json['notificationId'] as num?)?.toInt(),
    );
  }

  String jsonEncodePayload() {
    return jsonEncode(toJson());
  }

  static NotificationPayload? tryDecode(String? jsonString) {
    if (jsonString == null || jsonString.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(jsonString);
      if (decoded is! Map<String, dynamic>) return null;
      final payload = NotificationPayload.fromJson(decoded);
      if (payload.type == NotificationType.note) {
        if (payload.targetNoteId.trim().isEmpty) return null;
      } else if (payload.type == NotificationType.task) {
        if (payload.taskId.trim().isEmpty) return null;
      }
      return payload;
    } catch (_) {
      // Fallback for simple legacy task payloads like `{"taskId": "..."}`
      try {
        final decoded = jsonDecode(jsonString);
        if (decoded is Map<String, dynamic> &&
            decoded.containsKey('taskId') &&
            decoded['type'] == null) {
          final taskId = decoded['taskId']?.toString() ?? '';
          if (taskId.trim().isEmpty) return null;
          return NotificationPayload(
            taskId: taskId,
            action: NotificationAction.fromString(decoded['action']?.toString()),
            userId: decoded['userId']?.toString(),
            notificationId: (decoded['notificationId'] as num?)?.toInt(),
          );
        }
      } catch (_) {}
      return null;
    }
  }
}
