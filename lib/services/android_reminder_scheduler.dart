import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;
import '../models/task_item.dart';
import '../models/reminder_mode.dart';
import '../models/reminder_schedule_result.dart';
import '../models/notification_action.dart';
import '../models/notification_payload.dart';
import '../models/recurrence_rule.dart';
import 'notification_action_handler.dart';
import 'reminder_scheduler.dart';
import 'recurrence_calculator.dart';
import 'notification_id_manager.dart';

/// Concrete implementation of ReminderScheduler using flutter_local_notifications
class AndroidReminderScheduler implements ReminderMaintenanceScheduler {
  static final AndroidReminderScheduler _instance =
      AndroidReminderScheduler._internal();
  factory AndroidReminderScheduler() => _instance;

  final FlutterLocalNotificationsPlugin _notificationsPlugin =
      FlutterLocalNotificationsPlugin();

  static const String legacyAlarmChannelIdV3 = 'quick_notes_alarm_channel_v3';
  static const String channelId = 'quick_notes_alarm_channel_v4';
  static const String channelName = 'Task Alarms';
  static const String channelDescription =
      'Full alarm ringtone notifications for task reminders';
  static const String notificationChannelIdV3 =
      'quick_notes_notification_channel_v3';
  static const String noteReminderChannelId = 'quicknotes_reminders_channel';
  static const String noteReminderChannelName = 'Note Reminders';
  static const String noteReminderChannelDescription =
      'Alarms and notification alerts for note reminders';

  static const AndroidNotificationChannel _noteReminderChannel =
      AndroidNotificationChannel(
    noteReminderChannelId,
    noteReminderChannelName,
    description: noteReminderChannelDescription,
    importance: Importance.max,
    playSound: true,
    enableVibration: true,
  );

  static const AndroidNotificationChannel _alarmChannelV4 =
      AndroidNotificationChannel(
    channelId,
    channelName,
    description: channelDescription,
    importance: Importance.max,
    playSound: true,
    sound:
        UriAndroidNotificationSound('content://settings/system/alarm_alert'),
    enableVibration: true,
    audioAttributesUsage: AudioAttributesUsage.alarm,
  );

  bool _isInitialized = false;
  Future<void>? _initFuture;
  bool _permissionRequestInProgress = false;
  String? _lastError;

  AndroidReminderScheduler._internal();

  bool get isInitialized => _isInitialized;
  String? get lastError => _lastError;

  /// Refreshes [tz.local] if the device's current timezone name or UTC offset
  /// no longer matches the cached location (e.g. on app resume or DST change).
  void refreshLocalTimezone({DateTime? nowOverride}) {
    try {
      final now = nowOverride ?? DateTime.now();
      final offset = now.timeZoneOffset;
      final sysZoneName = now.timeZoneName;

      bool needsUpdate = false;
      try {
        final currentTzNow = tz.TZDateTime.now(tz.local);
        if (currentTzNow.timeZoneOffset != offset ||
            (tz.timeZoneDatabase.locations.containsKey(sysZoneName) &&
                tz.local.name != sysZoneName)) {
          needsUpdate = true;
        }
      } catch (_) {
        needsUpdate = true;
      }

      if (!needsUpdate) return;

      if (tz.timeZoneDatabase.locations.containsKey(sysZoneName)) {
        tz.setLocalLocation(tz.getLocation(sysZoneName));
        return;
      }
      for (final location in tz.timeZoneDatabase.locations.values) {
        final tzNow = tz.TZDateTime.now(location);
        if (tzNow.timeZoneOffset == offset) {
          tz.setLocalLocation(location);
          return;
        }
      }
    } catch (_) {}
  }

  @visibleForTesting
  void resetForTesting() {
    _isInitialized = false;
    _initFuture = null;
    _permissionRequestInProgress = false;
    _lastError = null;
  }

  @override
  Future<void> initialize() async {
    if (_isInitialized) return;
    _initFuture ??= _performInitialize();
    try {
      await _initFuture;
    } finally {
      if (!_isInitialized) {
        _initFuture = null;
      }
    }
  }

  Future<void> _performInitialize() async {
    if (_isInitialized) return;

    if (kIsWeb) {
      _isInitialized = true;
      return;
    }

    try {
      // 1. Initialize timezone database
      tz_data.initializeTimeZones();

      // 2. Configure Android initialization settings
      const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
      const initSettings = InitializationSettings(android: androidInit);

      await _notificationsPlugin.initialize(
        settings: initSettings,
        onDidReceiveNotificationResponse:
            NotificationActionHandler.handleForegroundResponse,
        onDidReceiveBackgroundNotificationResponse: notificationTapBackground,
      );

      // 3. Set local timezone location matching device timeZoneOffset
      refreshLocalTimezone();

      // 4. Create Notification & Alarm Channels (strictly non-UI; no permission prompts at startup)
      const notificationChannel = AndroidNotificationChannel(
        notificationChannelIdV3,
        'Task Notifications',
        description: 'Standard notifications for task reminders',
        importance: Importance.high,
        playSound: true,
        enableVibration: true,
      );

      final androidPlugin =
          _notificationsPlugin.resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();

      if (androidPlugin != null) {
        try {
          await androidPlugin.deleteNotificationChannel(
              channelId: 'quick_notes_tasks');
          await androidPlugin.deleteNotificationChannel(
              channelId: 'quick_notes_alarm_channel_v2');
        } catch (_) {}

        try {
          await androidPlugin.createNotificationChannel(notificationChannel);
        } catch (e) {
          _lastError = e.toString();
          debugPrint('Error creating notification channel: $e');
        }

        try {
          await androidPlugin.createNotificationChannel(_alarmChannelV4);
        } catch (e) {
          _lastError = e.toString();
          debugPrint('Error creating alarm channel v4: $e');
        }

        try {
          await androidPlugin.createNotificationChannel(_noteReminderChannel);
        } catch (e) {
          _lastError = e.toString();
          debugPrint('Error creating note reminder channel: $e');
        }
      }

      _isInitialized = true;
      if (kDebugMode) {
        debugPrint(
            'AndroidReminderScheduler successfully initialized for timezone ${tz.local.name}.');
      }

      // Check if cold start app launch was triggered by a notification tap (safe in background isolates)
      try {
        final launchDetails =
            await _notificationsPlugin.getNotificationAppLaunchDetails();
        if (launchDetails != null &&
            launchDetails.didNotificationLaunchApp &&
            launchDetails.notificationResponse != null) {
          if (kDebugMode) {
            debugPrint(
                'NOTIFICATION COLD LAUNCH: payload=${launchDetails.notificationResponse?.payload}');
          }
          NotificationActionHandler.handleForegroundResponse(
              launchDetails.notificationResponse!);
        }
      } catch (e) {
        debugPrint('Error checking notification app launch details: $e');
      }
    } catch (e) {
      debugPrint('Error initializing AndroidReminderScheduler: $e');
      _isInitialized = true; // Fallback ready state to prevent blocking engine
    }
  }

  @override
  Future<ReminderPermissionStatus> checkPermissionStatus() async {
    if (kIsWeb) {
      return const ReminderPermissionStatus(
        notificationsEnabled: true,
        exactAlarmsAllowed: true,
      );
    }

    final androidPlugin =
        _notificationsPlugin.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    if (androidPlugin == null) {
      return const ReminderPermissionStatus(
        notificationsEnabled: true,
        exactAlarmsAllowed: true,
      );
    }

    bool notificationsEnabled = true;
    bool exactAlarmsAllowed = false;

    try {
      notificationsEnabled =
          (await androidPlugin.areNotificationsEnabled()) ?? true;
    } catch (_) {
      notificationsEnabled = true;
    }

    try {
      exactAlarmsAllowed =
          (await androidPlugin.canScheduleExactNotifications()) ?? false;
    } catch (_) {
      exactAlarmsAllowed = false;
    }

    return ReminderPermissionStatus(
      notificationsEnabled: notificationsEnabled,
      exactAlarmsAllowed: exactAlarmsAllowed,
    );
  }

  @override
  Future<bool> requestNotificationPermission() async {
    if (kIsWeb) return true;
    final androidPlugin =
        _notificationsPlugin.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    if (androidPlugin == null) return true;
    if (_permissionRequestInProgress) return false;

    _permissionRequestInProgress = true;
    try {
      await androidPlugin.requestNotificationsPermission();
      return (await androidPlugin.areNotificationsEnabled()) ?? false;
    } catch (e) {
      _lastError = e.toString();
      debugPrint('Error requesting notification permission: $e');
      return false;
    } finally {
      _permissionRequestInProgress = false;
    }
  }

  @override
  Future<bool> requestExactAlarmPermission() async {
    if (kIsWeb) return true;
    final androidPlugin =
        _notificationsPlugin.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    if (androidPlugin == null) return true;
    if (_permissionRequestInProgress) return false;

    _permissionRequestInProgress = true;
    try {
      await androidPlugin.requestExactAlarmsPermission();
      return (await androidPlugin.canScheduleExactNotifications()) ?? false;
    } catch (e) {
      _lastError = e.toString();
      debugPrint('Error requesting exact alarm permission: $e');
      return false;
    } finally {
      _permissionRequestInProgress = false;
    }
  }

  @override
  Future<bool> scheduleReminder(TaskItem task) async {
    final result = await scheduleReminderDetailed(task);
    return result.isScheduled;
  }

  @override
  Future<ReminderScheduleResult> scheduleReminderDetailed(
    TaskItem task, {
    bool preserveExistingOnFailure = false,
  }) async {
    if (kIsWeb) {
      if (!task.reminderEnabled ||
          task.reminderMode == ReminderMode.off ||
          task.reminderTime == null) {
        return const ReminderScheduleResult.notRequired();
      }
      return const ReminderScheduleResult(
        status: ReminderScheduleStatus.scheduled,
        exactAlarmGranted: true,
        notificationsEnabled: true,
      );
    }

    if (!_isInitialized) {
      await initialize();
    } else {
      refreshLocalTimezone();
    }

    if (!task.reminderEnabled ||
        task.reminderMode == ReminderMode.off ||
        task.reminderTime == null) {
      return const ReminderScheduleResult.notRequired();
    }

    final reminderUtc = task.reminderTime!.toUtc();
    final nowUtc = DateTime.now().toUtc();

    // Do not schedule past or current-instant reminders
    if (!reminderUtc.isAfter(nowUtc)) {
      return const ReminderScheduleResult(
        status: ReminderScheduleStatus.pastReminderTime,
        exactAlarmGranted: true,
        notificationsEnabled: true,
        errorMessage: 'Reminder time is in the past.',
      );
    }

    final permStatus = await checkPermissionStatus();
    if (!permStatus.exactAlarmsAllowed) {
      // Clear any stale cached alarm entry without invoking zonedSchedule or falling back to inexact.
      await cancelReminder(task.notificationId);
      _lastError = 'Exact alarm permission is not granted.';
      return ReminderScheduleResult(
        status: ReminderScheduleStatus.exactAlarmPermissionDenied,
        exactAlarmGranted: false,
        notificationsEnabled: permStatus.notificationsEnabled,
        errorMessage: _lastError,
      );
    }

    bool primaryScheduled = false;
    try {
      final tzScheduledTime = tz.TZDateTime.from(reminderUtc, tz.local);
      final tzNowLocal = tz.TZDateTime.from(nowUtc, tz.local);

      final String targetChannelId;
      final Importance targetImportance;
      final Priority targetPriority;
      final AndroidNotificationSound? targetSound;
      final AndroidNotificationCategory targetCategory;
      final AudioAttributesUsage targetAudioUsage;

      if (task.reminderMode == ReminderMode.notification) {
        targetChannelId = notificationChannelIdV3;
        targetImportance = Importance.high;
        targetPriority = Priority.high;
        targetSound = null; // Standard notification chime
        targetCategory = AndroidNotificationCategory.reminder;
        targetAudioUsage = AudioAttributesUsage.notification;
      } else {
        targetChannelId = channelId;
        targetImportance = Importance.max;
        targetPriority = Priority.max;
        targetSound = const UriAndroidNotificationSound(
            'content://settings/system/alarm_alert');
        targetCategory = AndroidNotificationCategory.alarm;
        targetAudioUsage = AudioAttributesUsage.alarm;
      }

      final androidDetails = AndroidNotificationDetails(
        targetChannelId,
        targetChannelId == notificationChannelIdV3
            ? 'Task Notifications'
            : 'Task Alarms',
        channelDescription:
            targetChannelId == notificationChannelIdV3
                ? 'Standard notifications for task reminders'
                : 'Full alarm ringtone notifications for task reminders',
        importance: targetImportance,
        priority: targetPriority,
        playSound: true,
        sound: targetSound,
        enableVibration: true,
        fullScreenIntent: false,
        audioAttributesUsage: targetAudioUsage,
        visibility: NotificationVisibility.public,
        category: targetCategory,
        actions: <AndroidNotificationAction>[
          const AndroidNotificationAction(
            'action_done',
            '✓ Mark Done',
            showsUserInterface: false,
            cancelNotification: true,
          ),
          const AndroidNotificationAction(
            'action_snooze',
            '😴 Snooze',
            showsUserInterface: false,
            cancelNotification: true,
          ),
          const AndroidNotificationAction(
            'action_open',
            '📖 Open',
            showsUserInterface: true,
            cancelNotification: true,
          ),
        ],
      );

      final notificationDetails = NotificationDetails(android: androidDetails);
      final payload = NotificationPayload(
        taskId: task.id,
        action: NotificationAction.open,
        userId: task.userId,
        notificationId: task.notificationId,
      ).jsonEncodePayload();

      // Recurrence matching components for standard intervals when the first
      // occurrence falls on the same cycle as Android's native next-fire date.
      DateTimeComponents? matchComponents;
      bool scheduleHorizons = false;
      if (task.isRecurring && task.recurrence != null) {
        final rec = task.recurrence!;
        final useNativeMatch =
            NotificationIdManager.usesNativeRecurrenceMatching(
          rec,
          tzNowLocal,
          tzScheduledTime,
        );
        if (useNativeMatch) {
          switch (rec.type) {
            case RecurrenceType.daily:
              matchComponents = DateTimeComponents.time;
              break;
            case RecurrenceType.weekly:
              matchComponents = DateTimeComponents.dayOfWeekAndTime;
              break;
            case RecurrenceType.monthly:
              matchComponents = DateTimeComponents.dayOfMonthAndTime;
              break;
            case RecurrenceType.yearly:
              matchComponents = DateTimeComponents.dateAndTime;
              break;
          }
        } else {
          scheduleHorizons = true;
        }
      }

      await _notificationsPlugin.zonedSchedule(
        id: task.notificationId,
        title: task.title,
        body: task.description.isNotEmpty ? task.description : 'Task Reminder',
        scheduledDate: tzScheduledTime,
        notificationDetails: notificationDetails,
        androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
        payload: payload,
        matchDateTimeComponents: matchComponents,
      );
      primaryScheduled = true;

      // For custom intervals (interval > 1) or later-cycle interval == 1
      // occurrences where native repeating would fire prematurely today:
      // Schedule a bounded forward horizon (next 2 occurrences) at exact times.
      final Set<int> scheduledHorizonIds = <int>{};
      if (scheduleHorizons && task.recurrence != null) {
        final rec = task.recurrence!;
        DateTime nextCandidate = reminderUtc;
        for (int step = 1; step <= 2; step++) {
          final nextStep =
              RecurrenceCalculator.nextOccurrence(nextCandidate, rec);
          if (nextStep == null) break;
          nextCandidate = nextStep;
          if (!nextCandidate.toUtc().isAfter(nowUtc)) {
            continue;
          }
          final tzHorizonTime = tz.TZDateTime.from(nextCandidate, tz.local);
          final horizonId =
              NotificationIdManager.getHorizonId(task.notificationId, step);
          await _notificationsPlugin.zonedSchedule(
            id: horizonId,
            title: task.title,
            body: task.description.isNotEmpty
                ? task.description
                : 'Task Reminder',
            scheduledDate: tzHorizonTime,
            notificationDetails: notificationDetails,
            androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
            payload: payload,
          );
          scheduledHorizonIds.add(horizonId);
        }
      }

      // Cancel only obsolete horizon alarms strictly after the replacement succeeds.
      for (final step in const [1, 2]) {
        final horizonId =
            NotificationIdManager.getHorizonId(task.notificationId, step);
        if (!scheduledHorizonIds.contains(horizonId)) {
          try {
            await _notificationsPlugin.cancel(id: horizonId);
          } catch (_) {}
        }
      }

      _lastError = null;
      if (kDebugMode) {
        debugPrint(
            'SCHEDULER ZONED [Success]: Task "${task.title}" (NotificationID: ${task.notificationId}) scheduled for $tzScheduledTime (match: $matchComponents)');
      }
      if (!permStatus.notificationsEnabled) {
        return const ReminderScheduleResult(
          status: ReminderScheduleStatus.scheduledNotificationsBlocked,
          exactAlarmGranted: true,
          notificationsEnabled: false,
          errorMessage: 'Notifications are disabled.',
        );
      }
      return const ReminderScheduleResult(
        status: ReminderScheduleStatus.scheduled,
        exactAlarmGranted: true,
        notificationsEnabled: true,
      );
    } on PlatformException catch (e) {
      _lastError = e.message ?? e.code;
      debugPrint('PlatformException in zonedSchedule for task ${task.id}: $e');
      if (e.code == 'exact_alarms_not_permitted') {
        await cancelReminder(task.notificationId);
        return ReminderScheduleResult(
          status: ReminderScheduleStatus.exactAlarmPermissionDenied,
          exactAlarmGranted: false,
          notificationsEnabled: permStatus.notificationsEnabled,
          errorMessage: _lastError,
        );
      }
      if (!preserveExistingOnFailure && !primaryScheduled) {
        await cancelReminder(task.notificationId);
      }
      return ReminderScheduleResult(
        status: ReminderScheduleStatus.platformFailure,
        exactAlarmGranted: permStatus.exactAlarmsAllowed,
        notificationsEnabled: permStatus.notificationsEnabled,
        errorMessage: _lastError,
      );
    } catch (e) {
      _lastError = e.toString();
      debugPrint('Error in zonedSchedule for task ${task.id}: $e');
      if (!preserveExistingOnFailure && !primaryScheduled) {
        await cancelReminder(task.notificationId);
      }
      return ReminderScheduleResult(
        status: ReminderScheduleStatus.platformFailure,
        exactAlarmGranted: permStatus.exactAlarmsAllowed,
        notificationsEnabled: permStatus.notificationsEnabled,
        errorMessage: _lastError,
      );
    }
  }

  @override
  Future<void> cancelReminder(int notificationId) async {
    if (kIsWeb) return;
    if (!_isInitialized) {
      await initialize();
    }

    try {
      for (final id
          in NotificationIdManager.getAllAssociatedIds(notificationId)) {
        await _notificationsPlugin.cancel(id: id);
      }
      if (kDebugMode) {
        debugPrint(
            'SCHEDULER CANCEL [Success]: NotificationID $notificationId (and horizon) cancelled.');
      }
    } catch (e) {
      debugPrint('Error cancelling notification $notificationId: $e');
    }
  }

  /// Schedules a single exact note reminder using the shared plugin instance,
  /// structured [NotificationPayload], and direct note notification ID.
  Future<bool> scheduleNoteReminder({
    required int notificationId,
    required String noteId,
    required String userId,
    required String title,
    required String body,
    required DateTime scheduledDate,
    bool isLocked = false,
  }) async {
    if (kIsWeb) return false;
    if (!_isInitialized) {
      await initialize();
    } else {
      refreshLocalTimezone();
    }
    if (scheduledDate.isBefore(DateTime.now())) {
      return false;
    }

    final permStatus = await checkPermissionStatus();
    if (!permStatus.notificationsEnabled || !permStatus.exactAlarmsAllowed) {
      return false;
    }

    final safeTitle = isLocked
        ? 'Locked Note'
        : 'Reminder: ${title.isNotEmpty ? title : 'Untitled'}';
    final safeBody = isLocked
        ? 'Locked note reminder'
        : (body.length > 50 ? '${body.substring(0, 50)}...' : body);

    final payload = NotificationPayload.note(
      noteId: noteId,
      userId: userId,
      notificationId: notificationId,
    );

    const androidDetails = AndroidNotificationDetails(
      noteReminderChannelId,
      noteReminderChannelName,
      channelDescription: noteReminderChannelDescription,
      importance: Importance.max,
      priority: Priority.high,
    );
    const details = NotificationDetails(android: androidDetails);
    final tzDateTime = tz.TZDateTime.from(scheduledDate, tz.local);

    try {
      await _notificationsPlugin.zonedSchedule(
        id: notificationId,
        title: safeTitle,
        body: safeBody,
        scheduledDate: tzDateTime,
        notificationDetails: details,
        androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
        payload: payload.jsonEncodePayload(),
      );
      if (kDebugMode) {
        debugPrint(
            'SCHEDULER NOTE [Success]: Note $noteId (NotificationID: $notificationId) scheduled for $tzDateTime');
      }
      return true;
    } catch (e) {
      _lastError = e.toString();
      debugPrint('Error scheduling note reminder $noteId: $e');
      return false;
    }
  }

  /// Cancels a note reminder using its direct [notificationId] ONLY.
  /// Never invokes [NotificationIdManager.getAllAssociatedIds].
  Future<void> cancelNoteReminder(int notificationId) async {
    if (kIsWeb) return;
    if (!_isInitialized) {
      await initialize();
    }
    try {
      await _notificationsPlugin.cancel(id: notificationId);
      if (kDebugMode) {
        debugPrint(
            'SCHEDULER NOTE CANCEL [Success]: NotificationID $notificationId cancelled.');
      }
    } catch (e) {
      debugPrint('Error cancelling note notification $notificationId: $e');
    }
  }

  @override
  Future<bool> ensureAlarmChannelReady() async {
    if (kIsWeb) return true;
    if (!_isInitialized) {
      await initialize();
    }
    final androidPlugin =
        _notificationsPlugin.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    if (androidPlugin == null) {
      return true;
    }
    try {
      await androidPlugin.createNotificationChannel(_alarmChannelV4);
      return true;
    } catch (e) {
      _lastError = e.toString();
      debugPrint('Error ensuring alarm channel v4 creation: $e');
      return false;
    }
  }

  @override
  Future<bool> cleanupLegacyAlarmChannelV3() async {
    if (kIsWeb) return true;
    if (!_isInitialized) {
      await initialize();
    }
    try {
      final androidPlugin =
          _notificationsPlugin.resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      if (androidPlugin == null) return true;
      final channels = await androidPlugin.getNotificationChannels();
      final hasLegacyV3 =
          channels != null && channels.any((c) => c.id == legacyAlarmChannelIdV3);
      if (!hasLegacyV3) {
        return true;
      }
      final active = await _notificationsPlugin.getActiveNotifications();
      final hasLiveV3ShadeNotification = active.any(
        (n) => n.channelId == legacyAlarmChannelIdV3,
      );
      if (hasLiveV3ShadeNotification) {
        return false;
      }
      await androidPlugin.deleteNotificationChannel(
        channelId: legacyAlarmChannelIdV3,
      );
      return true;
    } catch (e) {
      _lastError = e.toString();
      debugPrint('Error cleaning up legacy alarm channel v3: $e');
      return false;
    }
  }

  @override
  Future<bool> cancelReminderStrict(int notificationId) async {
    if (kIsWeb) return true;
    if (!_isInitialized) {
      await initialize();
    }
    try {
      for (final id
          in NotificationIdManager.getAllAssociatedIds(notificationId)) {
        await _notificationsPlugin.cancel(id: id);
      }
      return true;
    } catch (e) {
      _lastError = e.toString();
      debugPrint(
          'Error cancelling notification $notificationId during migration: $e');
      return false;
    }
  }

  @override
  Future<List<({int id, String? payload})>>
      getPendingNotificationPayloads() async {
    if (kIsWeb) return const [];
    if (!_isInitialized) {
      await initialize();
    }
    try {
      final pendingRequests =
          await _notificationsPlugin.pendingNotificationRequests();
      return pendingRequests
          .map((req) => (id: req.id, payload: req.payload))
          .toList();
    } catch (e) {
      _lastError = e.toString();
      debugPrint('Error fetching pending notification payloads: $e');
      return const [];
    }
  }

  @override
  Future<List<int>> getPendingNotificationIds() async {
    if (kIsWeb) return [];
    if (!_isInitialized) {
      await initialize();
    }

    try {
      final pendingRequests =
          await _notificationsPlugin.pendingNotificationRequests();
      return pendingRequests.map((req) => req.id).toList();
    } catch (e) {
      debugPrint('Error fetching pendingNotificationRequests: $e');
      return [];
    }
  }
}
