import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/controllers/account_controller.dart';
import 'package:quick_notes/controllers/backup_restore_controller.dart';
import 'package:quick_notes/models/current_user.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/providers/notes_provider.dart';
import 'package:quick_notes/providers/tasks_provider.dart';
import 'package:quick_notes/repositories/user_repository.dart';
import 'package:quick_notes/services/backup/auto_backup_scheduler.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/backup_storage_adapter.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/views/screens/account/account_settings_screen.dart';
import 'package:quick_notes/views/screens/backup_restore_screen.dart';
import 'package:quick_notes/views/widgets/new_image_widget.dart';

class _NoOpStorageAdapter implements BackupStorageAdapter {
  @override
  Future<void> deleteBackup(String remoteFileId) async {}

  @override
  Future<File> downloadBackup({
    required String remoteFileId,
    required File destinationLocalFile,
  }) async =>
      destinationLocalFile;

  @override
  Future<List<RemoteBackupMetadata>> listBackups() async => const [];

  @override
  Future<RemoteBackupMetadata> uploadBackup({
    required File localBackupFile,
    required BackupManifest manifest,
  }) async {
    throw UnimplementedError();
  }
}

class _NoOpScheduler extends AutoBackupScheduler {
  _NoOpScheduler() : super(sessionManager: SessionManager());
  @override
  Future<void> initialize({Function? customCallbackDispatcher}) async {}
  @override
  Future<void> handleFrequencyChanged(String userId) async {}
  @override
  Future<bool> scheduleForUser(String userId) async => false;
  @override
  Future<void> cancelForUser(String userId) async {}
}

// Valid 1x1 transparent PNG
const _valid1x1PngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory isolatedRootDir;
  final secureStorageStore = <String, String>{};

  setUpAll(() async {
    isolatedRootDir =
        Directory.systemTemp.createTempSync('quicknotes_widget_qa_root_');
    SharedPreferences.setMockInitialValues({});

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async => isolatedRootDir.path,
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall call) async {
        final args = Map<String, dynamic>.from(call.arguments as Map? ?? {});
        if (call.method == 'write') {
          secureStorageStore[args['key'] as String] = args['value'] as String;
        } else if (call.method == 'read') {
          return secureStorageStore[args['key'] as String];
        } else if (call.method == 'delete') {
          secureStorageStore.remove(args['key'] as String);
        }
        return null;
      },
    );

    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  tearDownAll(() async {
    if (isolatedRootDir.existsSync()) {
      try {
        isolatedRootDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    secureStorageStore.clear();
    BackupOperationLock().resetLocalState();
    await SessionManager().init();
  });

  group('UI & Widget QA Checks', () {
    testWidgets(
      'W1 [FIXED REGRESSION]. Restored attachment:// URI renders cleanly in NewImageWidget and missing attachment shows deterministic placeholder',
      (WidgetTester tester) async {
        final imagesDir = Directory(p.join(isolatedRootDir.path, 'images'))
          ..createSync(recursive: true);
        final realImg = File(p.join(imagesDir.path, 'restored_pic.png'))
          ..writeAsBytesSync(base64Decode(_valid1x1PngBase64));

        // 1. Control check: `file://` URI resolves properly and does NOT show error widget
        await tester.runAsync(() async {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: NewImageWidget(
                    imagePath: 'file://${realImg.path}',
                    onTap: () {},
                    onResize: (_) {},
                    onDelete: () {},
                  ),
                ),
              ),
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 100));
        });
        await tester.pump();
        expect(find.text('Error loading image'), findsNothing);

        // 2. P0-2 fix check: restored `attachment://restored_pic.png` resolves via
        // AttachmentUriResolver to <docsDir>/images/restored_pic.png and renders cleanly!
        await tester.runAsync(() async {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: NewImageWidget(
                    imagePath: 'attachment://restored_pic.png',
                    onTap: () {},
                    onResize: (_) {},
                    onDelete: () {},
                  ),
                ),
              ),
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 100));
        });
        await tester.pump();
        expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
        expect(find.text('Error loading image'), findsNothing);

        // 3. Missing attachment renders deterministic broken-image placeholder rather than crashing
        await tester.runAsync(() async {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: NewImageWidget(
                    imagePath: 'attachment://definitely_missing_pic.png',
                    onTap: () {},
                    onResize: (_) {},
                    onDelete: () {},
                  ),
                ),
              ),
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 100));
        });
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
        expect(find.text('Error loading image'), findsOneWidget);
      },
    );

    testWidgets(
      'W2 [M6 FIXED]. BackupRestoreScreen renders with zero RenderFlex overflow across 320px, 360px, 411px and 1.3x font scaling',
      (WidgetTester tester) async {
        final viewports = <Size>[
          const Size(320, 640),
          const Size(360, 800),
          const Size(411, 915),
        ];

        for (final viewport in viewports) {
          await tester.binding.setSurfaceSize(viewport);
          await SessionManager().saveSession(
            userId: 'usr_widget_qa',
            sessionType: SessionType.google,
          );

          final capturedErrors = <FlutterErrorDetails>[];
          final prevOnError = FlutterError.onError;
          FlutterError.onError = (details) => capturedErrors.add(details);

          try {
            final controller = BackupRestoreController(
              backupEngine: BackupEngine(sessionManager: SessionManager()),
              restoreEngine: RestoreEngine(sessionManager: SessionManager()),
              storageAdapter: _NoOpStorageAdapter(),
              sessionManager: SessionManager(),
              autoBackupScheduler: _NoOpScheduler(),
            );

            await tester.pumpWidget(
              MultiProvider(
                providers: [
                  ChangeNotifierProvider(create: (_) => NotesProvider()),
                  ChangeNotifierProvider(create: (_) => TasksProvider()),
                ],
                child: MaterialApp(
                  builder: (context, child) => MediaQuery(
                    data: MediaQuery.of(context)
                        .copyWith(textScaler: const TextScaler.linear(1.3)),
                    child: child!,
                  ),
                  home: BackupRestoreScreen(controller: controller),
                ),
              ),
            );
            await tester.pumpAndSettle();
          } finally {
            FlutterError.onError = prevOnError;
          }

          final overflowErrors = capturedErrors
              .where(
                  (e) => e.exceptionAsString().contains('RenderFlex overflowed'))
              .toList();
          expect(overflowErrors, isEmpty,
              reason:
                  'M6: BackupRestoreScreen must have zero RenderFlex overflow at ${viewport.width}px');
        }
        await tester.binding.setSurfaceSize(null);
      },
    );

    testWidgets(
      'W3 [M6 FIXED]. AccountSettingsScreen renders Offline & Authenticated states cleanly across 320px, 360px, 411px and 1.25x font scaling',
      (WidgetTester tester) async {
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final viewports = <Size>[
          const Size(320, 640),
          const Size(360, 800),
          const Size(411, 915),
        ];

        for (final sessionType in [SessionType.offline, SessionType.google]) {
          for (final viewport in viewports) {
            await tester.binding.setSurfaceSize(viewport);

            await SessionManager().saveSession(
              userId: 'usr_acc_qa_${sessionType.name}',
              sessionType: sessionType,
            );
            await UserRepository().saveUser(CurrentUser(
              id: 'usr_acc_qa_${sessionType.name}',
              email: sessionType == SessionType.google
                  ? 'very.long.qa.account@example.com'
                  : 'offline@local.quicknotes',
              displayName: 'QA Auditor Long Name',
              sessionType: sessionType,
              isOffline: sessionType == SessionType.offline,
              createdAt: DateTime.utc(2026, 6, 1),
            ));

            final capturedErrors = <FlutterErrorDetails>[];
            final prevOnError = FlutterError.onError;
            FlutterError.onError = (details) => capturedErrors.add(details);

            try {
              final controller = AccountController(
                sessionManager: SessionManager(),
                userRepository: UserRepository(),
              );

              await tester.pumpWidget(
                MaterialApp(
                  builder: (context, child) => MediaQuery(
                    data: MediaQuery.of(context)
                        .copyWith(textScaler: const TextScaler.linear(1.25)),
                    child: child!,
                  ),
                  home: AccountSettingsScreen(controller: controller),
                ),
              );
              await tester.pumpAndSettle();
            } finally {
              FlutterError.onError = prevOnError;
            }

            final overflowErrors = capturedErrors
                .where((e) =>
                    e.exceptionAsString().contains('RenderFlex overflowed'))
                .toList();
            expect(overflowErrors, isEmpty,
                reason:
                    'M6: AccountSettingsScreen (${sessionType.name}) must have zero overflow at ${viewport.width}px');
          }
        }
      },
    );
  });
}
