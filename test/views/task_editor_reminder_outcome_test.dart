import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/providers/tasks_provider.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/services/android_reminder_scheduler.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/clock_service.dart';
import 'package:quick_notes/services/task_engine.dart';
import 'package:quick_notes/services/widget_data_adapter.dart';
import 'package:quick_notes/views/screens/create_task_screen.dart';
import 'package:quick_notes/views/widgets/create_task_bottom_sheet.dart';
import 'package:quick_notes/views/widgets/reminder_permission_banner.dart';

class _InMemoryTasksRepository implements TasksRepository {
  final List<TaskItem> db = [];
  int _nextNotificationId = 1000;

  @override
  Future<List<TaskItem>> getTasks() async => List.from(db);

  @override
  Future<List<TaskItem>> getTasksForDate(DateTime date) async =>
      db.where((t) => t.dueDate.day == date.day).toList();

  @override
  Future<int> insertTask(TaskItem task) async {
    db.add(task);
    return 1;
  }

  @override
  Future<int> updateTask(TaskItem task) async {
    final idx = db.indexWhere((t) => t.id == task.id);
    if (idx != -1) {
      db[idx] = task;
    }
    return 1;
  }

  @override
  Future<List<TaskItem>> getTrashTasks() async =>
      db.where((t) => t.isDeleted).toList();

  @override
  Future<int> trashTask(String id) async {
    final idx = db.indexWhere((t) => t.id == id);
    if (idx != -1) {
      db[idx] = db[idx].copyWith(isDeleted: true, deletedAt: DateTime.now());
    }
    return 1;
  }

  @override
  Future<int> restoreTask(String id) async {
    final idx = db.indexWhere((t) => t.id == id);
    if (idx != -1) {
      db[idx] = db[idx].copyWith(isDeleted: false, clearDeletedAt: true);
    }
    return 1;
  }

  @override
  Future<int> deleteTask(String id) async {
    db.removeWhere((t) => t.id == id);
    return 1;
  }

  @override
  Future<int> emptyTrash() async {
    db.removeWhere((t) => t.isDeleted);
    return 1;
  }

  @override
  Future<int> generateUniqueNotificationId() async => _nextNotificationId++;
}

/// In-memory BackupOperationLock fake that avoids real dart:io file locking
/// inside widget-test FakeAsync zones while reproducing same-isolate
/// foreground mutation ref-counting semantics.
class _FakeBackupOperationLock extends Fake implements BackupOperationLock {
  static bool _isForegroundMutation(String? op) =>
      op == BackupOperationLock.taskMutationOperation ||
      op == BackupOperationLock.noteMutationOperation;

  bool _isLocked = false;
  String? _currentOperation;
  int _foregroundMutationRefCount = 0;

  void reset() {
    _isLocked = false;
    _currentOperation = null;
    _foregroundMutationRefCount = 0;
  }

  @override
  bool get isLocked => _isLocked;

  @override
  String? get currentOperation => _currentOperation;

  @override
  Future<bool> isLockedGlobally({File? lockFile}) async => _isLocked;

  @override
  bool get hasCustomLockFile => false;

  @override
  bool get isInRestoreCompletionCallback => false;

  @override
  Future<bool> acquire({
    required String operation,
    required String userId,
    Duration timeout = const Duration(minutes: 5),
    SharedPreferences? prefs,
    File? lockFile,
    bool skipFileLockInTest = false,
    bool allowInMemoryFallbackInTest = false,
  }) async {
    if (_isLocked) {
      if (_isForegroundMutation(operation) &&
          _isForegroundMutation(_currentOperation)) {
        _foregroundMutationRefCount++;
        return true;
      }
      return false;
    }
    _isLocked = true;
    _currentOperation = operation;
    _foregroundMutationRefCount = _isForegroundMutation(operation) ? 1 : 0;
    return true;
  }

  @override
  Future<void> release({SharedPreferences? prefs}) async {
    if (!_isLocked) return;
    if (_isForegroundMutation(_currentOperation) &&
        _foregroundMutationRefCount > 1) {
      _foregroundMutationRefCount--;
      return;
    }
    _isLocked = false;
    _currentOperation = null;
    _foregroundMutationRefCount = 0;
  }

  @override
  Future<void> runWithRestoreCompletionCallback(
      Future<void> Function() action) async {
    await action();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const MethodChannel notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const MethodChannel homeWidgetChannel = MethodChannel('home_widget');
  const MethodChannel pathProviderChannel =
      MethodChannel('plugins.flutter.io/path_provider');
  const EventChannel homeWidgetUpdatesChannel =
      EventChannel('home_widget/updates');

  late List<MethodCall> notificationCalls;
  late Map<int, Map<String, dynamic>> scheduledAlarms;
  late bool notificationsEnabled;
  late bool exactAlarmsAllowed;
  late bool grantNotificationsOnRequest;
  late bool grantExactAlarmOnRequest;
  late PlatformException? Function(MethodCall call)? zonedScheduleFailure;
  late Completer<void>? zonedScheduleGate;

  late _InMemoryTasksRepository repository;
  late AndroidReminderScheduler scheduler;
  late _FakeBackupOperationLock fakeBackupLock;
  late Directory tempTestDir;
  late TaskEngine engine;
  TasksProvider? provider;

  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  setUp(() async {
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    AndroidReminderScheduler().resetForTesting();
    WidgetDataAdapter.instance.resetForTesting();
    SharedPreferences.setMockInitialValues({});

    notificationCalls = [];
    scheduledAlarms = {};
    notificationsEnabled = true;
    exactAlarmsAllowed = true;
    grantNotificationsOnRequest = true;
    grantExactAlarmOnRequest = true;
    zonedScheduleFailure = null;
    zonedScheduleGate = null;
    provider = null;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(homeWidgetChannel, (call) async => true);

    tempTestDir =
        Directory.systemTemp.createTempSync('task_editor_reminder_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      pathProviderChannel,
      (call) async => tempTestDir.path,
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      homeWidgetUpdatesChannel,
      MockStreamHandler.inline(onListen: (_, __) {}),
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, (MethodCall call) async {
      notificationCalls.add(call);
      switch (call.method) {
        case 'initialize':
          return true;
        case 'getNotificationAppLaunchDetails':
          return <String, dynamic>{'notificationLaunchedApp': false};
        case 'createNotificationChannel':
        case 'deleteNotificationChannel':
          return null;
        case 'areNotificationsEnabled':
          return notificationsEnabled;
        case 'canScheduleExactNotifications':
          return exactAlarmsAllowed;
        case 'requestNotificationsPermission':
          notificationsEnabled = grantNotificationsOnRequest;
          return grantNotificationsOnRequest;
        case 'requestExactAlarmsPermission':
          exactAlarmsAllowed = grantExactAlarmOnRequest;
          return grantExactAlarmOnRequest;
        case 'zonedSchedule':
          if (zonedScheduleGate != null) {
            await zonedScheduleGate!.future;
          }
          final error = zonedScheduleFailure?.call(call);
          if (error != null) {
            throw error;
          }
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final id = args['id'] as int;
          scheduledAlarms[id] = args;
          return null;
        case 'cancel':
          final args = call.arguments;
          final int? id = args is Map ? args['id'] as int? : args as int?;
          if (id != null) {
            scheduledAlarms.remove(id);
          }
          return null;
        case 'pendingNotificationRequests':
          return scheduledAlarms.values
              .map((args) => <String, dynamic>{
                    'id': args['id'],
                    'title': args['title'],
                    'body': args['body'],
                    'payload': args['payload'],
                  })
              .toList();
        default:
          return null;
      }
    });

    repository = _InMemoryTasksRepository();
    scheduler = AndroidReminderScheduler();
    fakeBackupLock = _FakeBackupOperationLock();
    engine = TaskEngine(
      repository: repository,
      clock: const SystemClock(),
      scheduler: scheduler,
      backupLock: fakeBackupLock,
      customDocumentsDir: tempTestDir,
    );
  });

  tearDown(() async {
    fakeBackupLock.reset();
    provider?.dispose();
    provider = null;
    AndroidReminderScheduler().resetForTesting();
    WidgetDataAdapter.instance.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(homeWidgetChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(homeWidgetUpdatesChannel, null);
    debugDefaultTargetPlatformOverride = null;
    try {
      if (tempTestDir.existsSync()) {
        tempTestDir.deleteSync(recursive: true);
      }
    } catch (_) {}
  });

  Future<void> runAndroidWidgetTest(
    WidgetTester tester,
    Future<void> Function(TasksProvider activeProvider) body,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      await tester.runAsync(() => engine.initialize());
      final activeProvider = TasksProvider(engine: engine);
      provider = activeProvider;
      await activeProvider.loadTasks();
      await body(activeProvider);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  DateTime futureDueDate() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day + 2, 14, 30);
  }

  Future<void> openTaskEditorScreen(
    WidgetTester tester,
    TasksProvider activeProvider,
  ) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final due = futureDueDate();
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<TasksProvider>.value(value: activeProvider),
        ],
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => TaskEditorScreen(initialDate: due),
                      ),
                    );
                  },
                  child: const Text('Open Editor'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open Editor'));
    await tester.pumpAndSettle();
  }

  Future<void> openCreateTaskBottomSheet(
    WidgetTester tester,
    TasksProvider activeProvider,
  ) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final due = futureDueDate();
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<TasksProvider>.value(value: activeProvider),
        ],
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () {
                    showModalBottomSheet<void>(
                      context: context,
                      isScrollControlled: true,
                      builder: (_) => CreateTaskBottomSheet(
                        initialDate: due,
                        initialTime: const TimeOfDay(hour: 14, minute: 30),
                      ),
                    );
                  },
                  child: const Text('Open Sheet'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open Sheet'));
    await tester.pumpAndSettle();
  }

  Finder findBottomSheetSaveButton() {
    return find.byWidgetPredicate(
      (w) =>
          w is Container &&
          w.decoration is ShapeDecoration &&
          (w.decoration as ShapeDecoration).color == const Color(0xFF0088FF) &&
          (w.decoration as ShapeDecoration).shape is OvalBorder,
    );
  }

  group('Gate 1 — TaskEditorScreen Reminder Outcome & Banner Tests', () {
    testWidgets(
        'exact-alarm granted shows no permission banner and saves with success SnackBar + TaskStatus.scheduled',
        (WidgetTester tester) async {
      exactAlarmsAllowed = true;
      notificationsEnabled = true;

      await runAndroidWidgetTest(tester, (activeProvider) async {
        await openTaskEditorScreen(tester, activeProvider);

        expect(find.byType(ReminderPermissionBanner), findsOneWidget);
        expect(
          find.text('Exact alarm access is required for on-time reminders.'),
          findsNothing,
        );

        await tester.enterText(
            find.widgetWithText(TextField, 'Add a task title'), 'Granted Task');
        await tester.ensureVisible(find.text('Save'));
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();

        expect(find.text('🎉 Task saved in Weekly Tasks'), findsOneWidget);
        expect(repository.db.single.status, TaskStatus.scheduled);
        expect(scheduledAlarms.containsKey(repository.db.single.notificationId),
            isTrue);
      });
    });

    testWidgets(
        'exact-alarm denied shows contextual banner, Allow triggers permission prompt, and denied save shows exact-alarm SnackBar with TaskStatus.waiting',
        (WidgetTester tester) async {
      exactAlarmsAllowed = false;
      notificationsEnabled = true;
      grantExactAlarmOnRequest = false;

      await runAndroidWidgetTest(tester, (activeProvider) async {
        await openTaskEditorScreen(tester, activeProvider);

        expect(
          find.text('Exact alarm access is required for on-time reminders.'),
          findsOneWidget,
        );
        expect(find.text('Allow'), findsOneWidget);

        // Tapping Allow triggers OS exact-alarm request
        await tester.ensureVisible(find.text('Allow'));
        await tester.tap(find.text('Allow'));
        await tester.pumpAndSettle();
        expect(
          notificationCalls
              .where((c) => c.method == 'requestExactAlarmsPermission')
              .length,
          1,
        );

        // Save while still denied
        await tester.enterText(
            find.widgetWithText(TextField, 'Add a task title'), 'Denied Task');
        await tester.ensureVisible(find.text('Save'));
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();

        expect(
          find.text(
              'Task saved, but exact reminder could not be scheduled — allow Alarms & reminders in Settings.'),
          findsOneWidget,
        );
        expect(find.text('Settings'), findsOneWidget);
        expect(repository.db.single.status, TaskStatus.waiting);
        expect(scheduledAlarms, isEmpty);
      });
    });

    testWidgets(
        'notifications disabled shows notification banner and truthful SnackBar while still scheduling exact alarm',
        (WidgetTester tester) async {
      exactAlarmsAllowed = true;
      notificationsEnabled = false;

      await runAndroidWidgetTest(tester, (activeProvider) async {
        await openTaskEditorScreen(tester, activeProvider);

        expect(
          find.text(
              'Notifications are disabled — alarms will fire without a visible alert.'),
          findsOneWidget,
        );
        expect(find.text('Enable'), findsOneWidget);

        await tester.enterText(find.widgetWithText(TextField, 'Add a task title'),
            'Blocked Notif Task');
        await tester.ensureVisible(find.text('Save'));
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();

        expect(
          find.text(
              'Task saved and exact alarm set, but notifications are disabled — alerts will not appear.'),
          findsOneWidget,
        );
        expect(find.text('Enable'), findsOneWidget);
        expect(repository.db.single.status, TaskStatus.scheduled);
        expect(scheduledAlarms.containsKey(repository.db.single.notificationId),
            isTrue);
      });
    });

    testWidgets(
        'zonedSchedule throwing generic PlatformException shows platform failure SnackBar and keeps TaskStatus.waiting',
        (WidgetTester tester) async {
      exactAlarmsAllowed = true;
      notificationsEnabled = true;
      zonedScheduleFailure = (_) => PlatformException(
            code: 'alarm_error',
            message: 'Simulated failure',
          );

      await runAndroidWidgetTest(tester, (activeProvider) async {
        await openTaskEditorScreen(tester, activeProvider);

        await tester.enterText(
            find.widgetWithText(TextField, 'Add a task title'), 'Throw Task');
        await tester.ensureVisible(find.text('Save'));
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();

        expect(
          find.text('Task saved, but the reminder could not be scheduled.'),
          findsOneWidget,
        );
        expect(repository.db.single.status, TaskStatus.waiting);
        expect(scheduledAlarms, isEmpty);
      });
    });

    testWidgets(
        'ReminderMode.off hides permission banner, schedules no OS alarm, and saves with TaskStatus.waiting',
        (WidgetTester tester) async {
      exactAlarmsAllowed = false;
      notificationsEnabled = false;

      await runAndroidWidgetTest(tester, (activeProvider) async {
        await openTaskEditorScreen(tester, activeProvider);

        // Banner visible while Notification mode is selected
        expect(
          find.text('Exact alarm access is required for on-time reminders.'),
          findsOneWidget,
        );

        // Switch to ReminderMode.off
        await tester.ensureVisible(find.text('Off'));
        await tester.tap(find.text('Off'));
        await tester.pumpAndSettle();

        // Banner hidden
        expect(find.byType(ReminderPermissionBanner), findsNothing);

        await tester.enterText(
            find.widgetWithText(TextField, 'Add a task title'),
            'No Reminder Task');
        await tester.ensureVisible(find.text('Save'));
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();

        expect(find.text('🎉 Task saved in Weekly Tasks'), findsOneWidget);
        expect(repository.db.single.reminderEnabled, isFalse);
        expect(repository.db.single.status, TaskStatus.waiting);
        expect(
          notificationCalls.where((c) => c.method == 'zonedSchedule'),
          isEmpty,
        );
      });
    });

    testWidgets(
        'rapid double-tap Save on TaskEditorScreen creates only 1 task and 1 alarm',
        (WidgetTester tester) async {
      zonedScheduleGate = Completer<void>();

      await runAndroidWidgetTest(tester, (activeProvider) async {
        await openTaskEditorScreen(tester, activeProvider);

        await tester.enterText(
            find.widgetWithText(TextField, 'Add a task title'),
            'Double Tap Task');
        await tester.ensureVisible(find.text('Save'));

        await tester.tap(find.text('Save'));
        await tester.pump(const Duration(milliseconds: 10));
        await tester.tap(find.text('Save'));
        await tester.pump(const Duration(milliseconds: 10));

        zonedScheduleGate!.complete();
        zonedScheduleGate = null;
        await tester.pumpAndSettle();

        expect(repository.db.length, 1);
        expect(activeProvider.tasks.length, 1);
        expect(
          notificationCalls.where((c) => c.method == 'zonedSchedule').length,
          1,
        );
      });
    });
  });

  group('Gate 1 — CreateTaskBottomSheet Reminder Outcome & Banner Tests', () {
    testWidgets(
        'exact-alarm denied shows banner and denied outcome SnackBar on save',
        (WidgetTester tester) async {
      exactAlarmsAllowed = false;
      notificationsEnabled = true;

      await runAndroidWidgetTest(tester, (activeProvider) async {
        await openCreateTaskBottomSheet(tester, activeProvider);

        expect(
          find.text('Exact alarm access is required for on-time reminders.'),
          findsOneWidget,
        );

        await tester.enterText(find.widgetWithText(TextField, 'Add a task title'),
            'Sheet Denied Task');
        await tester.tap(findBottomSheetSaveButton());
        await tester.pumpAndSettle();

        expect(
          find.text(
              'Task saved, but exact reminder could not be scheduled — allow Alarms & reminders in Settings.'),
          findsOneWidget,
        );
        expect(repository.db.single.status, TaskStatus.waiting);
        expect(scheduledAlarms, isEmpty);
      });
    });

    testWidgets(
        'notifications disabled shows notification banner and truthful SnackBar while scheduling exact alarm',
        (WidgetTester tester) async {
      exactAlarmsAllowed = true;
      notificationsEnabled = false;

      await runAndroidWidgetTest(tester, (activeProvider) async {
        await openCreateTaskBottomSheet(tester, activeProvider);

        expect(
          find.text(
              'Notifications are disabled — alarms will fire without a visible alert.'),
          findsOneWidget,
        );

        await tester.enterText(find.widgetWithText(TextField, 'Add a task title'),
            'Sheet Notif Blocked');
        await tester.tap(findBottomSheetSaveButton());
        await tester.pumpAndSettle();

        expect(
          find.text(
              'Task saved and exact alarm set, but notifications are disabled — alerts will not appear.'),
          findsOneWidget,
        );
        expect(repository.db.single.status, TaskStatus.scheduled);
        expect(scheduledAlarms.containsKey(repository.db.single.notificationId),
            isTrue);
      });
    });

    testWidgets(
        'zonedSchedule throw on CreateTaskBottomSheet shows failure SnackBar and keeps TaskStatus.waiting',
        (WidgetTester tester) async {
      exactAlarmsAllowed = true;
      notificationsEnabled = true;
      zonedScheduleFailure = (_) => PlatformException(
            code: 'alarm_error',
            message: 'Bottom sheet failure',
          );

      await runAndroidWidgetTest(tester, (activeProvider) async {
        await openCreateTaskBottomSheet(tester, activeProvider);
        await tester.enterText(find.widgetWithText(TextField, 'Add a task title'),
            'Sheet Throw Task');
        await tester.tap(findBottomSheetSaveButton());
        await tester.pumpAndSettle();

        expect(
          find.text('Task saved, but the reminder could not be scheduled.'),
          findsOneWidget,
        );
        expect(repository.db.single.status, TaskStatus.waiting);
      });
    });

    testWidgets(
        'ReminderMode.off on CreateTaskBottomSheet hides banner, skips scheduling, and saves with success SnackBar',
        (WidgetTester tester) async {
      exactAlarmsAllowed = false;
      notificationsEnabled = false;

      await runAndroidWidgetTest(tester, (activeProvider) async {
        await openCreateTaskBottomSheet(tester, activeProvider);

        expect(
          find.text('Exact alarm access is required for on-time reminders.'),
          findsOneWidget,
        );

        await tester.ensureVisible(find.text('Off'));
        await tester.tap(find.text('Off'));
        await tester.pumpAndSettle();

        expect(find.byType(ReminderPermissionBanner), findsNothing);

        await tester.enterText(find.widgetWithText(TextField, 'Add a task title'),
            'Sheet Off Task');
        await tester.tap(findBottomSheetSaveButton());
        await tester.pumpAndSettle();

        expect(find.text('🎉 Task saved in Weekly Tasks'), findsOneWidget);
        expect(repository.db.single.reminderEnabled, isFalse);
        expect(repository.db.single.status, TaskStatus.waiting);
        expect(
          notificationCalls.where((c) => c.method == 'zonedSchedule'),
          isEmpty,
        );
      });
    });

    testWidgets(
        'rapid double-tap save on CreateTaskBottomSheet creates only 1 task and 1 alarm',
        (WidgetTester tester) async {
      zonedScheduleGate = Completer<void>();

      await runAndroidWidgetTest(tester, (activeProvider) async {
        await openCreateTaskBottomSheet(tester, activeProvider);
        await tester.enterText(find.widgetWithText(TextField, 'Add a task title'),
            'Sheet Double Tap');

        final saveBtn = findBottomSheetSaveButton();
        await tester.tap(saveBtn);
        await tester.pump(const Duration(milliseconds: 10));
        await tester.tap(saveBtn);
        await tester.pump(const Duration(milliseconds: 10));

        zonedScheduleGate!.complete();
        zonedScheduleGate = null;
        await tester.pumpAndSettle();

        expect(repository.db.length, 1);
        expect(activeProvider.tasks.length, 1);
        expect(
          notificationCalls.where((c) => c.method == 'zonedSchedule').length,
          1,
        );
      });
    });
  });
}
