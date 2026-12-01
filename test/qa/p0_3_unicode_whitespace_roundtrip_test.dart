// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/services/backup/attachment_uri_resolver.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_format.dart';
import 'package:quick_notes/services/backup/backup_integrity.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_serializer.dart';
import 'package:quick_notes/services/backup/backup_validation_result.dart';
import 'package:quick_notes/services/backup/backup_validator.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/restore_result.dart';
import 'package:quick_notes/services/backup/zip_decoder.dart';
import 'package:quick_notes/services/backup/zip_encoder.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/storage_service.dart';
import 'package:quick_notes/views/widgets/fullscreen_image_viewer.dart';
import 'package:quick_notes/views/widgets/new_image_widget.dart';
import 'package:quick_notes/views/widgets/rich_text_controller.dart';

const _valid1x1PngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

/// Produces a spec-valid PNG containing a distinct `tEXt` chunk so each attachment
/// has unique byte contents and an independent `package:crypto` SHA-256 digest.
Uint8List _buildUniqueValidPng(String tag) {
  final base = base64Decode(_valid1x1PngBase64);
  const iendLength = 12;
  final head = base.sublist(0, base.length - iendLength);
  final iend = base.sublist(base.length - iendLength);

  final chunkType = ascii.encode('tEXt');
  final chunkData = utf8.encode('qa_tag\x00$tag');
  final crcInput = <int>[...chunkType, ...chunkData];
  final crc = ZipEncoder.computeCrc32(crcInput);

  final chunkHeader = ByteData(4)
    ..setUint32(0, chunkData.length, Endian.big);
  final chunkCrc = ByteData(4)..setUint32(0, crc, Endian.big);

  final out = BytesBuilder()
    ..add(head)
    ..add(chunkHeader.buffer.asUint8List())
    ..add(chunkType)
    ..add(chunkData)
    ..add(chunkCrc.buffer.asUint8List())
    ..add(iend);
  return Uint8List.fromList(out.toBytes());
}

String _sha256(List<int> bytes) => crypto.sha256.convert(bytes).toString();

/// Encodes a synthetic legacy ZIP archive with GPB flags == 0 and raw byte names
/// (e.g. Latin-1 `codeUnits & 0xFF`, raw UTF-8, or literal `%20` names).
List<int> _encodeLegacyZip({
  required List<({String name, List<int> rawNameBytes, List<int> bytes})>
      entries,
}) {
  final buffer = BytesBuilder();
  final cdOffsets = <int>[];

  for (final e in entries) {
    final crc = ZipEncoder.computeCrc32(e.bytes);
    final size = e.bytes.length;
    cdOffsets.add(buffer.length);

    final lh = ByteData(30)
      ..setUint32(0, 0x04034b50, Endian.little)
      ..setUint16(4, 20, Endian.little)
      ..setUint16(6, 0, Endian.little) // Legacy GPB = 0
      ..setUint16(8, 0, Endian.little)
      ..setUint32(14, crc, Endian.little)
      ..setUint32(18, size, Endian.little)
      ..setUint32(22, size, Endian.little)
      ..setUint16(26, e.rawNameBytes.length, Endian.little);
    buffer
      ..add(lh.buffer.asUint8List())
      ..add(e.rawNameBytes)
      ..add(e.bytes);
  }

  final cdStart = buffer.length;
  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    final crc = ZipEncoder.computeCrc32(e.bytes);
    final size = e.bytes.length;
    final cd = ByteData(46)
      ..setUint32(0, 0x02014b50, Endian.little)
      ..setUint16(4, 20, Endian.little)
      ..setUint16(6, 20, Endian.little)
      ..setUint16(8, 0, Endian.little)
      ..setUint16(10, 0, Endian.little)
      ..setUint32(16, crc, Endian.little)
      ..setUint32(20, size, Endian.little)
      ..setUint32(24, size, Endian.little)
      ..setUint16(28, e.rawNameBytes.length, Endian.little)
      ..setUint32(42, cdOffsets[i], Endian.little);
    buffer
      ..add(cd.buffer.asUint8List())
      ..add(e.rawNameBytes);
  }

  final cdSize = buffer.length - cdStart;
  final eocd = ByteData(22)
    ..setUint32(0, 0x06054b50, Endian.little)
    ..setUint16(8, entries.length, Endian.little)
    ..setUint16(10, entries.length, Endian.little)
    ..setUint32(12, cdSize, Endian.little)
    ..setUint32(16, cdStart, Endian.little);
  buffer.add(eocd.buffer.asUint8List());
  return buffer.toBytes();
}

Future<void> _pumpAndSettleImages(WidgetTester tester, Widget widget) async {
  await tester.pumpWidget(widget);
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pump();
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;

  late Directory isolatedRootDir;
  late Directory docsDir;
  late Directory backupDir;
  late Directory externalDir;
  late DatabaseService dbService;
  late NotesRepository notesRepo;
  late FoldersRepository foldersRepo;
  late TasksRepository tasksRepo;
  late SessionManager sessionManager;
  late BackupEngine backupEngine;
  late RestoreEngine restoreEngine;
  final Map<String, String> secureStorageStore = <String, String>{};

  setUpAll(() async {
    isolatedRootDir =
        Directory.systemTemp.createTempSync('quicknotes_p0_3_qa_');
    SharedPreferences.setMockInitialValues({});

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async => docsDir.path,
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

  tearDownAll(() {
    AttachmentUriResolver.resetCacheForTest();
    if (isolatedRootDir.existsSync()) {
      try {
        isolatedRootDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  setUp(() async {
    AttachmentUriResolver.resetCacheForTest();
    final stamp = DateTime.now().microsecondsSinceEpoch.toString();
    docsDir = Directory(p.join(isolatedRootDir.path, 'docs_$stamp'))
      ..createSync(recursive: true);
    backupDir = Directory(p.join(isolatedRootDir.path, 'bkp_$stamp'))
      ..createSync(recursive: true);
    externalDir = Directory(p.join(isolatedRootDir.path, 'ext_$stamp'))
      ..createSync(recursive: true);

    secureStorageStore.clear();
    SharedPreferences.setMockInitialValues({});

    dbService = DatabaseService.instance;
    final db = await dbService.database;
    await db.delete('notes');
    await db.delete('folders');
    await db.delete('tasks');
    await db.delete('sync_outbox');
    await db.delete('users');
    await db.delete('user_identities');
    await db.delete('user_profiles');

    sessionManager = SessionManager();
    await sessionManager.init();
    await sessionManager.saveSession(
      userId: 'google_p0_3_user',
      sessionType: SessionType.google,
    );

    notesRepo = SqliteNotesRepository(dbService: dbService);
    foldersRepo = SqliteFoldersRepository(dbService: dbService);
    tasksRepo = SqliteTasksRepository(dbService: dbService);

    backupEngine = BackupEngine(
      foldersRepo: foldersRepo,
      notesRepo: notesRepo,
      tasksRepo: tasksRepo,
      sessionManager: sessionManager,
      dbService: dbService,
    );
    restoreEngine = RestoreEngine(
      dbService: dbService,
      sessionManager: sessionManager,
      backupEngine: backupEngine,
    );
  });

  group('P0-3 (C2) — ZIP Container UTF-8 & Flag Preservation', () {
    test(
        'Z1. ZipEncoder/ZipDecoder round-trips ASCII, spaces, Unicode, emoji, combining accents, and special punctuation with GPB flag 0x0800',
        () {
      final names = [
        'attachments/photo.png',
        'attachments/my photo.png',
        'attachments/my  photo.png',
        'attachments/photo with spaces 01.png',
        'attachments/फोटो.png',
        'attachments/फोटो_नमस्ते.png',
        'attachments/फोटो_नमस्ते_📸.png',
        'attachments/café.png',
        'attachments/naïve résumé.png',
        'attachments/image#1.png',
        'attachments/image?1.png',
        'attachments/(photo) 01.png',
        'attachments/[photo] 01.png',
        'attachments/Mix ASCII_फोटो_naïve résumé_📸 (01).png',
        'attachments/${'फोटो space '.padRight(120, 'x')}.png',
      ];

      final inputs = names
          .map((name) => ZipInputEntry(
                name: name,
                bytes: _buildUniqueValidPng(name),
              ))
          .toList();

      final zipBytes = ZipEncoder.encode(inputs);
      final decoded = ZipDecoder.decode(zipBytes);

      expect(decoded.length, equals(inputs.length));
      for (var i = 0; i < inputs.length; i++) {
        expect(decoded[i].name, equals(inputs[i].name));
        expect(
          _sha256(decoded[i].data),
          equals(_sha256(inputs[i].bytes)),
        );
      }

      // Inspect raw Local File Header & Central Directory GPB bit 11 (0x0800):
      // Entry 0 (pure ASCII) keeps GPB == 0; non-ASCII entries set 0x0800.
      final bd = ByteData.sublistView(Uint8List.fromList(zipBytes));
      expect(bd.getUint16(6, Endian.little), equals(0),
          reason: 'ASCII entry must keep flags == 0');
      var offset = 0;
      var entryIndex = 0;
      while (offset + 30 <= zipBytes.length) {
        final sig = bd.getUint32(offset, Endian.little);
        if (sig != 0x04034b50) break;
        final flags = bd.getUint16(offset + 6, Endian.little);
        final compSize = bd.getUint32(offset + 18, Endian.little);
        final nameLen = bd.getUint16(offset + 26, Endian.little);
        final extraLen = bd.getUint16(offset + 28, Endian.little);
        final hasNonAscii =
            inputs[entryIndex].name.codeUnits.any((c) => c > 0x7F);
        expect(flags, equals(hasNonAscii ? 0x0800 : 0));
        offset += 30 + nameLen + extraLen + compSize;
        entryIndex++;
      }
    });

    test(
        'Z2. ZipDecoder remains backward-compatible with legacy GPB=0 Latin-1 and GPB=0 UTF-8 archives',
        () {
      const latin1Name = 'attachments/café.png'; // é == 0xE9 in Latin-1
      const utf8Name = 'attachments/फोटो_📸.png';
      final payload1 = _buildUniqueValidPng('legacy_latin1');
      final payload2 = _buildUniqueValidPng('legacy_utf8');

      final legacyZip = _encodeLegacyZip(entries: [
        (
          name: latin1Name,
          rawNameBytes: latin1Name.codeUnits.map((c) => c & 0xFF).toList(),
          bytes: payload1,
        ),
        (
          name: utf8Name,
          rawNameBytes: utf8.encode(utf8Name),
          bytes: payload2,
        ),
      ]);

      final decoded = ZipDecoder.decode(legacyZip);
      expect(decoded.map((e) => e.name).toList(), equals([latin1Name, utf8Name]));
      expect(_sha256(decoded[0].data), equals(_sha256(payload1)));
      expect(_sha256(decoded[1].data), equals(_sha256(payload2)));
    });
  });

  group('P0-3 (C2) — Balanced Markdown, URI Parsing & Normalization Edge Cases',
      () {
    test(
        'M1. AttachmentUriResolver & RichTextEditingController handle balanced parentheses, brackets, double spaces, # and ?, plus P0-2 queries',
        () {
      const filenames = [
        '(photo) 01.png',
        'photo (1).png',
        '[photo] 01.png',
        'my  photo.png',
        'फोटो_नमस्ते_📸.png',
        'image#1.png',
        'image?1.png',
        'naïve résumé.png',
      ];

      for (final name in filenames) {
        final mdWithWidth = 'Text ![alt [1]](attachment://$name?width=320) tail';
        final matches = AttachmentUriResolver.findMarkdownImages(mdWithWidth);
        expect(matches.length, equals(1), reason: 'Failed match for $name');
        expect(matches.first.alt, equals('alt [1]'));
        expect(matches.first.destination, equals('attachment://$name?width=320'));

        final parsed = AttachmentUriResolver.parse(matches.first.destination);
        expect(parsed.cleanUri, equals('attachment://$name'));
        expect(parsed.filename, equals(name));
        expect(parsed.width, equals(320.0));

        // Plain URI without query
        final parsedPlain = AttachmentUriResolver.parse('attachment://$name');
        expect(parsedPlain.cleanUri, equals('attachment://$name'));
        expect(parsedPlain.filename, equals(name));
        expect(parsedPlain.query, isNull);
        expect(parsedPlain.fragment, isNull);

        // RichTextEditingController full markdown -> StyledChar -> markdown round-trip
        final controller = RichTextEditingController();
        controller.setMarkdown('![cap](attachment://$name)');
        final regenerated =
            generateMarkdownFromStyledChars(controller.styledChars);
        expect(regenerated, equals('![cap](attachment://$name)'),
            reason: 'RichTextEditingController corrupted $name');
      }

      // P0-2 regression guard: real query/fragment on normal filenames still split cleanly
      final p02Resized = AttachmentUriResolver.parse(
          'attachment://diagram.png?width=300&height=200#sec');
      expect(p02Resized.cleanUri, equals('attachment://diagram.png'));
      expect(p02Resized.width, equals(300.0));
      expect(p02Resized.height, equals(200.0));
      expect(p02Resized.fragment, equals('sec'));

      final p02Fragment =
          AttachmentUriResolver.parse('attachment://basic.png#hero-section');
      expect(p02Fragment.cleanUri, equals('attachment://basic.png'));
      expect(p02Fragment.fragment, equals('hero-section'));
    });

    test(
        'M2. Required URI/percent-encoding edge cases normalize and resolve cleanly without double-encoding',
        () async {
      final imagesDir = Directory(p.join(docsDir.path, 'images'))
        ..createSync(recursive: true);

      final uriPairs = <(String diskName, String noteRef, bool requiresPosix)>[
        ('my photo.png', 'attachment://my photo.png', false),
        ('my photo.png', 'attachment://my%20photo.png', false),
        ('फोटो.png', 'attachment://फोटो.png', false),
        (
          'फोटो.png',
          'attachment://%E0%A4%AB%E0%A5%8B%E0%A4%9F%E0%A5%8B.png',
          false
        ),
        ('image#1.png', 'attachment://image#1.png', false),
        ('image#1.png', 'attachment://image%231.png', false),
        ('image?1.png', 'attachment://image?1.png', true),
        ('image?1.png', 'attachment://image%3F1.png', true),
      ];

      for (final item in uriPairs) {
        final (diskName, noteRef, requiresPosix) = item;
        final expectedBytes = _buildUniqueValidPng(noteRef);

        // Always test serializer normalization when clean target is passed + string resolution
        final resolvedNoDisk = AttachmentUriResolver.parse(noteRef);
        expect(resolvedNoDisk.isAttachmentScheme, isTrue);

        if (Platform.isWindows && requiresPosix) {
          // Windows NTFS rejects '?' in filesystem filenames, so test serializer, ZIP,
          // and BackupValidator on virtual archive inputs cleanly on Windows.
          final folder = Folder(
            id: 'f_q',
            name: 'WinNTFS Guard',
            createdAt: DateTime.utc(2026, 7, 1),
          );
          final note = Note(
            id: 'n_q_${noteRef.hashCode}',
            userId: 'google_p0_3_user',
            title: 'Virtual ? Note',
            content: '![pic](attachment://$diskName)',
            tags: const [],
            attachments: const [
              {'id': 'att_q', 'path': 'attachment://image?1.png'}
            ],
            folderId: folder.id,
            createdAt: DateTime.utc(2026, 7, 1),
            updatedAt: DateTime.utc(2026, 7, 1),
            colorValue: 0xFFFFFFFF,
          );
          final foldersJson = BackupSerializer.serializeFolders([folder]);
          final notesJson = BackupSerializer.serializeNotes([note]);
          final tasksJson = BackupSerializer.serializeTasks(const []);
          final checksums = {
            BackupFormat.foldersDataFileName:
                BackupIntegrity.sha256String(foldersJson),
            BackupFormat.notesDataFileName:
                BackupIntegrity.sha256String(notesJson),
            BackupFormat.tasksDataFileName:
                BackupIntegrity.sha256String(tasksJson),
            'attachments/$diskName':
                BackupIntegrity.sha256Bytes(expectedBytes),
          };
          final m = BackupManifest(
            backupId: 'bkp_q_virtual',
            createdAt: DateTime.utc(2026, 7, 1),
            identity: BackupManifestIdentity(
              provider: 'google',
              providerUserIdHash:
                  BackupIntegrity.sha256String('google_p0_3_user'),
              email: 'p03@quicknotes.app',
            ),
            contents: BackupContentCounts(
                folders: 1, notes: 1, tasks: 0, attachments: 1),
            checksums: checksums,
          );
          checksums['manifest'] = m.computeManifestChecksum();
          final finalManifest = BackupManifest(
            backupId: m.backupId,
            createdAt: m.createdAt,
            identity: m.identity,
            contents: m.contents,
            checksums: checksums,
          );
          final zipBytes = ZipEncoder.encode([
            ZipInputEntry(
                name: BackupFormat.manifestFileName,
                bytes: utf8.encode(finalManifest.toJsonString())),
            ZipInputEntry(
                name: BackupFormat.foldersDataFileName,
                bytes: utf8.encode(foldersJson)),
            ZipInputEntry(
                name: BackupFormat.notesDataFileName,
                bytes: utf8.encode(notesJson)),
            ZipInputEntry(
                name: BackupFormat.tasksDataFileName,
                bytes: utf8.encode(tasksJson)),
            ZipInputEntry(name: 'attachments/$diskName', bytes: expectedBytes),
          ]);
          final validation = await BackupValidator.validate(
            archiveInput: BackupArchiveInput.fromZipBytes(zipBytes),
          );
          expect(validation.isValid, isTrue,
              reason: 'Virtual ? validation failed: ${validation.errors}');
          continue;
        }

        // Clean docsDir per sub-case so previous test file does not bleed over
        for (final f in imagesDir.listSync()) {
          f.deleteSync(recursive: true);
        }
        final diskFile = File(p.join(imagesDir.path, diskName))
          ..writeAsBytesSync(expectedBytes, flush: true);

        final resolvedPath = AttachmentUriResolver.resolveLocalPathSync(
          noteRef,
          docsDirPath: docsDir.path,
        );
        expect(File(resolvedPath).existsSync(), isTrue);
        expect(_sha256(File(resolvedPath).readAsBytesSync()),
            equals(_sha256(expectedBytes)));

        final norm = BackupSerializer.normalizeAttachmentUri(
          noteRef,
          docsDirPath: docsDir.path,
        );
        expect(norm, equals('attachment://$diskName'));

        final fileUriStr = Uri.file(diskFile.path).toString();
        expect(
          BackupSerializer.normalizeAttachmentUri(fileUriStr,
              docsDirPath: docsDir.path),
          equals('attachment://$diskName'),
        );
      }
    });
  });

  group('P0-3 (C2) — Complete 16-Item End-to-End Matrix + Collision & Legacy',
      () {
    test(
        'E1. Full lifecycle backup -> .qnb ZIP -> BackupValidator -> wipe -> RestoreEngine -> SQLite -> AttachmentUriResolver -> crypto SHA-256 verification across all matrix filenames',
        () async {
      final imagesDir = Directory(p.join(docsDir.path, 'images'))
        ..createSync(recursive: true);

      // Construct long filename staying within cross-platform temp path margins on Windows
      final longUnicodeName =
          'long_${'नमस्ते space '.padRight(100, 'a')}end.png';

      // Wait: filenames containing '?' are illegal on Windows NTFS (Platform.isWindows).
      // We test image?1.png on the filesystem when !Platform.isWindows and verify its
      // URI/Markdown/ZIP/Validator round-trip separately even on Windows.
      final matrixFilenames = <String>[
        'photo.png',
        'my photo.png',
        'my  photo.png',
        'photo with spaces 01.png',
        'फोटो.png',
        'फोटो_नमस्ते.png',
        'फोटो_नमस्ते_📸.png',
        'café.png',
        'naïve résumé.png',
        'image#1.png',
        if (!Platform.isWindows) 'image?1.png',
        '(photo) 01.png',
        '[photo] 01.png',
        'Mixed ASCII_हिंदी_café_📸 2026 (v1).png',
        longUnicodeName,
        'my_photo.png', // distinct from 'my photo.png'
        'photo (1).png', // distinct from 'photo.png'
      ];

      final expectedHashes = <String, String>{};
      final folder = Folder(
        id: 'f_matrix',
        name: 'Matrix Folder 📸',
        createdAt: DateTime.utc(2026, 7, 1),
      );
      await foldersRepo.insertFolder(folder);

      for (var i = 0; i < matrixFilenames.length; i++) {
        final name = matrixFilenames[i];
        final bytes = _buildUniqueValidPng('matrix_$i:$name');
        expectedHashes[name] = _sha256(bytes);

        final file = File(p.join(imagesDir.path, name))
          ..writeAsBytesSync(bytes, flush: true);

        // Alternate between file:// URI, Uri.file(...) percent-encoded, and raw disk path!
        final sourceRef = i % 3 == 0
            ? Uri.file(file.path).toString()
            : i % 3 == 1
                ? 'file://${file.path}'
                : file.path;

        await notesRepo.insertNote(Note(
          id: 'n_matrix_$i',
          userId: 'google_p0_3_user',
          title: 'Matrix $i: $name',
          content: 'Intro ![item_$i]($sourceRef)\nSecond ![resized]($sourceRef?width=250)',
          tags: const [],
          attachments: [
            {'id': 'att_$i', 'path': sourceRef}
          ],
          folderId: folder.id,
          createdAt: DateTime.utc(2026, 7, 1, 10, i),
          updatedAt: DateTime.utc(2026, 7, 1, 10, i),
          colorValue: 0xFFFFFFFF,
        ));
      }

      // 1. Backup
      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(bkpRes.success, isTrue, reason: bkpRes.error);
      final qnbBytes = File(bkpRes.filePath!).readAsBytesSync();

      // 2. Inspect exact ZIP entries
      final zipEntries = ZipDecoder.decode(qnbBytes);
      for (final name in matrixFilenames) {
        final entry = zipEntries.where((e) => e.name == 'attachments/$name').toList();
        expect(entry.length, equals(1),
            reason: 'Missing exact ZIP entry for attachments/$name');
        expect(_sha256(entry.first.data), equals(expectedHashes[name]));
      }

      // 3. Validate via BackupValidator
      final validation = await BackupValidator.validate(
        archiveInput: BackupArchiveInput.fromZipBytes(qnbBytes),
      );
      expect(validation.isValid, isTrue, reason: '${validation.errors}');

      // 4. Simulate clean reinstall / device wipe (wipe DB + docsDir!)
      final db = await dbService.database;
      await db.delete('notes');
      await db.delete('folders');
      await db.delete('tasks');
      if (imagesDir.existsSync()) {
        imagesDir.deleteSync(recursive: true);
      }
      AttachmentUriResolver.resetCacheForTest();

      // 5. Restore
      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: bkpRes.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue, reason: restoreRes.error?.message);

      // 6. Verify restored DB references, filesystem exactness, SHA-256, & AttachmentUriResolver
      final restoredNotes = await notesRepo.getNotes();
      expect(restoredNotes.length, equals(matrixFilenames.length));

      for (var i = 0; i < matrixFilenames.length; i++) {
        final name = matrixFilenames[i];
        final restoredNote =
            restoredNotes.firstWhere((n) => n.id == 'n_matrix_$i');
        expect(
          restoredNote.content,
          equals('Intro ![item_$i](attachment://$name)\nSecond ![resized](attachment://$name)'),
        );
        expect(
          restoredNote.attachments.first['path'],
          equals('attachment://$name'),
        );

        final resolvedPath = await AttachmentUriResolver.resolveLocalPath(
          'attachment://$name',
          docsDirPath: docsDir.path,
        );
        final resolvedFile = File(resolvedPath);
        expect(resolvedFile.existsSync(), isTrue,
            reason: 'Restored file missing for $name');
        expect(p.basename(resolvedFile.path), equals(name),
            reason: 'Filename mutated during restore for $name');
        expect(
          _sha256(resolvedFile.readAsBytesSync()),
          equals(expectedHashes[name]),
          reason: 'SHA-256 mismatch for $name',
        );
      }
    });

    test(
        'E2. Cross-directory same-basename collision (different bytes) preserves both images distinctly while identical bytes deduplicate',
        () async {
      final dirA = Directory(p.join(externalDir.path, 'album_a'))
        ..createSync(recursive: true);
      final dirB = Directory(p.join(externalDir.path, 'album_b'))
        ..createSync(recursive: true);

      final bytesA = _buildUniqueValidPng('album_a_photo');
      final bytesB = _buildUniqueValidPng('album_b_photo');
      final bytesShared = _buildUniqueValidPng('shared_logo');

      final fileA = File(p.join(dirA.path, 'photo.png'))
        ..writeAsBytesSync(bytesA);
      final fileB = File(p.join(dirB.path, 'photo.png'))
        ..writeAsBytesSync(bytesB);
      final shared1 = File(p.join(dirA.path, 'shared.png'))
        ..writeAsBytesSync(bytesShared);
      final shared2 = File(p.join(dirB.path, 'shared.png'))
        ..writeAsBytesSync(bytesShared);

      await notesRepo.insertNote(Note(
        id: 'n_col_1',
        userId: 'google_p0_3_user',
        title: 'Album A',
        content: '![a](${fileA.path})\n![s1](${shared1.path})',
        tags: const [],
        attachments: [
          {'id': 'a1', 'path': fileA.path},
          {'id': 's1', 'path': shared1.path},
        ],
        createdAt: DateTime.utc(2026, 7, 1, 12, 0),
        updatedAt: DateTime.utc(2026, 7, 1, 12, 0),
        colorValue: 0xFFFFFFFF,
      ));
      await notesRepo.insertNote(Note(
        id: 'n_col_2',
        userId: 'google_p0_3_user',
        title: 'Album B',
        content: '![b](${fileB.path})\n![s2](${shared2.path})',
        tags: const [],
        attachments: [
          {'id': 'b1', 'path': fileB.path},
          {'id': 's2', 'path': shared2.path},
        ],
        createdAt: DateTime.utc(2026, 7, 1, 12, 1),
        updatedAt: DateTime.utc(2026, 7, 1, 12, 1),
        colorValue: 0xFFFFFFFF,
      ));

      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(bkpRes.success, isTrue, reason: bkpRes.error);

      final entries =
          ZipDecoder.decode(File(bkpRes.filePath!).readAsBytesSync());
      final attNames = entries
          .where((e) => e.name.startsWith('attachments/'))
          .map((e) => e.name)
          .toList();
      // Expect exactly 3 attachments: photo.png, photo_2.png, and deduplicated shared.png
      expect(attNames.length, equals(3), reason: 'Entries: $attNames');
      expect(attNames, containsAll([
        'attachments/photo.png',
        'attachments/photo_2.png',
        'attachments/shared.png',
      ]));

      // Clean wipe & restore
      final db = await dbService.database;
      await db.delete('notes');
      externalDir.deleteSync(recursive: true);

      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: bkpRes.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue, reason: restoreRes.error?.message);

      final n1 = (await notesRepo.getNoteById('n_col_1'))!;
      final n2 = (await notesRepo.getNoteById('n_col_2'))!;
      final img1 = AttachmentUriResolver.findMarkdownImages(n1.content).first;
      final img2 = AttachmentUriResolver.findMarkdownImages(n2.content).first;

      expect(img1.destination, isNot(equals(img2.destination)));
      final f1 = File(AttachmentUriResolver.resolveLocalPathSync(
          img1.destination,
          docsDirPath: docsDir.path));
      final f2 = File(AttachmentUriResolver.resolveLocalPathSync(
          img2.destination,
          docsDirPath: docsDir.path));
      expect(_sha256(f1.readAsBytesSync()), equals(_sha256(bytesA)));
      expect(_sha256(f2.readAsBytesSync()), equals(_sha256(bytesB)));
    });

    test(
        'E3. Backward compatibility: legacy GPB=0 .qnb backups (percent-encoded and Latin-1/UTF-8 names) validate and restore cleanly',
        () async {
      final pngSpace = _buildUniqueValidPng('legacy_space');
      final pngLatin = _buildUniqueValidPng('legacy_latin');
      const spaceEntry = 'attachments/my photo.png';
      const latinEntry = 'attachments/café.png';

      final folder = Folder(
          id: 'f_leg', name: 'Legacy', createdAt: DateTime.utc(2026, 1, 1));
      final note = Note(
        id: 'n_leg',
        userId: 'google_p0_3_user',
        title: 'Legacy Spaces & Percent',
        content:
            '![s](attachment://my%20photo.png)\n![l](attachment://café.png)',
        tags: const [],
        attachments: const [
          {'id': 'l1', 'path': 'attachment://my%20photo.png'},
          {'id': 'l2', 'path': 'attachment://café.png'},
        ],
        folderId: folder.id,
        createdAt: DateTime.utc(2026, 1, 1),
        updatedAt: DateTime.utc(2026, 1, 1),
        colorValue: 0xFFFFFFFF,
      );

      final foldersJson = BackupSerializer.serializeFolders([folder]);
      final notesJson = BackupSerializer.serializeNotes([note]);
      final tasksJson = BackupSerializer.serializeTasks(const []);
      final checksums = {
        BackupFormat.foldersDataFileName:
            BackupIntegrity.sha256String(foldersJson),
        BackupFormat.notesDataFileName: BackupIntegrity.sha256String(notesJson),
        BackupFormat.tasksDataFileName: BackupIntegrity.sha256String(tasksJson),
        spaceEntry: BackupIntegrity.sha256Bytes(pngSpace),
        latinEntry: BackupIntegrity.sha256Bytes(pngLatin),
      };
      final m = BackupManifest(
        backupId: 'bkp_legacy_compat',
        createdAt: DateTime.utc(2026, 1, 1),
        identity: BackupManifestIdentity(
          provider: 'google',
          providerUserIdHash: BackupIntegrity.sha256String('google_p0_3_user'),
          email: 'p03@quicknotes.app',
        ),
        contents: BackupContentCounts(
            folders: 1, notes: 1, tasks: 0, attachments: 2),
        checksums: checksums,
      );
      checksums['manifest'] = m.computeManifestChecksum();
      final finalManifest = BackupManifest(
        backupId: m.backupId,
        createdAt: m.createdAt,
        identity: m.identity,
        contents: m.contents,
        checksums: checksums,
      );

      final legacyZip = _encodeLegacyZip(entries: [
        (
          name: BackupFormat.manifestFileName,
          rawNameBytes: utf8.encode(BackupFormat.manifestFileName),
          bytes: utf8.encode(finalManifest.toJsonString()),
        ),
        (
          name: BackupFormat.foldersDataFileName,
          rawNameBytes: utf8.encode(BackupFormat.foldersDataFileName),
          bytes: utf8.encode(foldersJson),
        ),
        (
          name: BackupFormat.notesDataFileName,
          rawNameBytes: utf8.encode(BackupFormat.notesDataFileName),
          bytes: utf8.encode(notesJson),
        ),
        (
          name: BackupFormat.tasksDataFileName,
          rawNameBytes: utf8.encode(BackupFormat.tasksDataFileName),
          bytes: utf8.encode(tasksJson),
        ),
        (
          name: spaceEntry,
          rawNameBytes: utf8.encode(spaceEntry),
          bytes: pngSpace,
        ),
        (
          name: latinEntry,
          rawNameBytes: latinEntry.codeUnits.map((c) => c & 0xFF).toList(),
          bytes: pngLatin,
        ),
      ]);

      final bkpFile = File(p.join(backupDir.path, 'legacy_compat.qnb'))
        ..writeAsBytesSync(legacyZip);

      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: bkpFile.path,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue, reason: restoreRes.error?.message);

      // Even percent-encoded `attachment://my%20photo.png` resolves to restored `my photo.png`!
      final pSpace = AttachmentUriResolver.resolveLocalPathSync(
        'attachment://my%20photo.png',
        docsDirPath: docsDir.path,
      );
      final pLatin = AttachmentUriResolver.resolveLocalPathSync(
        'attachment://café.png',
        docsDirPath: docsDir.path,
      );
      expect(File(pSpace).existsSync(), isTrue);
      expect(_sha256(File(pSpace).readAsBytesSync()), equals(_sha256(pngSpace)));
      expect(File(pLatin).existsSync(), isTrue);
      expect(_sha256(File(pLatin).readAsBytesSync()), equals(_sha256(pngLatin)));
    });

    if (Platform.isWindows) {
      test(
          'E4. Platform-limitation documentation guard: NTFS rejects literal ? in OS paths without silent normalization; RestoreEngine fails atomically',
          () async {
        final qBytes = _buildUniqueValidPng('win_ntfs_q');
        const qName = 'image?1.png';
        final note = Note(
          id: 'n_win_q',
          userId: 'google_p0_3_user',
          title: 'NTFS Question Mark',
          content: '![q](attachment://$qName)',
          tags: const [],
          attachments: const [
            {'id': 'q1', 'path': 'attachment://$qName'}
          ],
          createdAt: DateTime.utc(2026, 7, 1),
          updatedAt: DateTime.utc(2026, 7, 1),
          colorValue: 0xFFFFFFFF,
        );
        final foldersJson = BackupSerializer.serializeFolders(const []);
        final notesJson = BackupSerializer.serializeNotes([note]);
        final tasksJson = BackupSerializer.serializeTasks(const []);
        final checksums = {
          BackupFormat.foldersDataFileName:
              BackupIntegrity.sha256String(foldersJson),
          BackupFormat.notesDataFileName:
              BackupIntegrity.sha256String(notesJson),
          BackupFormat.tasksDataFileName:
              BackupIntegrity.sha256String(tasksJson),
          'attachments/$qName': BackupIntegrity.sha256Bytes(qBytes),
        };
        final m = BackupManifest(
          backupId: 'bkp_win_q',
          createdAt: DateTime.utc(2026, 7, 1),
          identity: BackupManifestIdentity(
            provider: 'google',
            providerUserIdHash:
                BackupIntegrity.sha256String('google_p0_3_user'),
            email: 'p03@quicknotes.app',
          ),
          contents: BackupContentCounts(
              folders: 0, notes: 1, tasks: 0, attachments: 1),
          checksums: checksums,
        );
        checksums['manifest'] = m.computeManifestChecksum();
        final finalM = BackupManifest(
          backupId: m.backupId,
          createdAt: m.createdAt,
          identity: m.identity,
          contents: m.contents,
          checksums: checksums,
        );
        final qnbFile = File(p.join(backupDir.path, 'win_q_guard.qnb'))
          ..writeAsBytesSync(ZipEncoder.encode([
            ZipInputEntry(
                name: BackupFormat.manifestFileName,
                bytes: utf8.encode(finalM.toJsonString())),
            ZipInputEntry(
                name: BackupFormat.foldersDataFileName,
                bytes: utf8.encode(foldersJson)),
            ZipInputEntry(
                name: BackupFormat.notesDataFileName,
                bytes: utf8.encode(notesJson)),
            ZipInputEntry(
                name: BackupFormat.tasksDataFileName,
                bytes: utf8.encode(tasksJson)),
            ZipInputEntry(name: 'attachments/$qName', bytes: qBytes),
          ]));

        final restoreRes = await restoreEngine.restoreFromBackup(
          backupFilePath: qnbFile.path,
          customDocumentsDir: docsDir,
        );
        expect(restoreRes.success, isFalse);
        expect(restoreRes.error?.type,
            equals(RestoreErrorType.attachmentRestoreFailed));
      });
    }
  });

  group('P0-3 (C2) — Restored Widget Rendering Verification', () {
    testWidgets(
        'W_P0_3. NewImageWidget and FullscreenImageViewer render restored double-space, paren, bracket, Unicode emoji, and # attachments',
        (WidgetTester tester) async {
      final imagesDir = Directory(p.join(docsDir.path, 'images'))
        ..createSync(recursive: true);

      const widgetNames = [
        'my  photo.png',
        '(photo) 01.png',
        '[photo] 01.png',
        'फोटो_नमस्ते_📸.png',
        'image#1.png',
        'naïve résumé.png',
      ];

      final expectedByName = <String, Uint8List>{};
      final restoreRes = await tester.runAsync(() async {
        for (var i = 0; i < widgetNames.length; i++) {
          final name = widgetNames[i];
          final bytes = _buildUniqueValidPng('widget_$i:$name');
          expectedByName[name] = bytes;
          final file = File(p.join(imagesDir.path, name))
            ..writeAsBytesSync(bytes, flush: true);

          await notesRepo.insertNote(Note(
            id: 'n_w_$i',
            userId: 'google_p0_3_user',
            title: 'Widget $i',
            content: '![w](${Uri.file(file.path)})',
            tags: const [],
            attachments: [
              {'id': 'w_$i', 'path': Uri.file(file.path).toString()}
            ],
            createdAt: DateTime.utc(2026, 7, 1, 14, i),
            updatedAt: DateTime.utc(2026, 7, 1, 14, i),
            colorValue: 0xFFFFFFFF,
          ));
        }

        final bkpRes = await backupEngine.createBackup(
          customBackupDir: backupDir,
          customDocumentsDir: docsDir,
        );
        expect(bkpRes.success, isTrue, reason: bkpRes.error);

        final db = await dbService.database;
        await db.delete('notes');
        imagesDir.deleteSync(recursive: true);
        AttachmentUriResolver.resetCacheForTest();

        return restoreEngine.restoreFromBackup(
          backupFilePath: bkpRes.filePath!,
          customDocumentsDir: docsDir,
        );
      });
      expect(restoreRes, isNotNull);
      expect(restoreRes!.success, isTrue, reason: restoreRes.error?.message);

      for (final name in widgetNames) {
        await tester.pumpWidget(const SizedBox());
        AttachmentUriResolver.resetCacheForTest();
        await _pumpAndSettleImages(
          tester,
          MaterialApp(
            key: UniqueKey(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    SizedBox(
                      width: 240,
                      child: NewImageWidget(
                        imagePath: 'attachment://$name',
                        width: 240,
                        caption: name,
                        onTap: () {},
                        onResize: (_) {},
                        onDelete: () {},
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        final imgWidgets =
            tester.widgetList<Image>(find.byType(Image)).toList();
        expect(imgWidgets, isNotEmpty,
            reason: 'NewImageWidget failed to render attachment://$name');
        final provider = imgWidgets.first.image;
        final eff = provider is ResizeImage ? provider.imageProvider : provider;
        expect(eff, isA<FileImage>());
        final renderedFile = (eff as FileImage).file;
        expect(p.basename(renderedFile.path), equals(name));
        expect(
          _sha256(renderedFile.readAsBytesSync()),
          equals(_sha256(expectedByName[name]!)),
        );

        // FullscreenImageViewer check
        await tester.pumpWidget(const SizedBox());
        AttachmentUriResolver.resetCacheForTest();
        await _pumpAndSettleImages(
          tester,
          MaterialApp(
            key: UniqueKey(),
            home: FullscreenImageViewer(
              imagePath: 'attachment://$name',
              heroTag: 'hero_${name.hashCode}',
            ),
          ),
        );
        final fsImages =
            tester.widgetList<Image>(find.byType(Image)).toList();
        expect(fsImages, isNotEmpty,
            reason: 'FullscreenImageViewer failed for $name');
        final fsEff = fsImages.first.image is ResizeImage
            ? (fsImages.first.image as ResizeImage).imageProvider
            : fsImages.first.image;
        expect(fsEff, isA<FileImage>());
        expect(
          _sha256((fsEff as FileImage).file.readAsBytesSync()),
          equals(_sha256(expectedByName[name]!)),
        );
      }

      // Direct cold resolution check
      await tester.pumpWidget(const SizedBox());
      AttachmentUriResolver.resetCacheForTest();
      final resolvedSync = await tester.runAsync(
        () => AttachmentUriResolver.resolveLocalPath(
          'attachment://फोटो_नमस्ते_📸.png',
          docsDirPath: docsDir.path,
        ),
      );
      expect(resolvedSync, isNotNull);
      expect(File(resolvedSync!).existsSync(), isTrue);
      expect(
        resolveSyncFileProvider('attachment://फोटो_नमस्ते_📸.png',
            docsDirPath: docsDir.path),
        isNotNull,
      );
    });
  });

  group('P0-3 Remediation — Targeted Defect & Matrix Tests', () {
    test(
        'R1. StorageService._stripOptionalQueryAndFragment preserves external image#1.png?width=250 and trailing query/fragment semantics',
        () async {
      final cacheDir = Directory(p.join(externalDir.path, 'cache_hash'))
        ..createSync(recursive: true);
      final extBytes = _buildUniqueValidPng('external_hash_resized');
      final extFile = File(p.join(cacheDir.path, 'image#1.png'))
        ..writeAsBytesSync(extBytes, flush: true);

      // Direct StorageService resolution for unencoded external file:// + ?width=250#sec
      final resolvedExt = StorageService.normalizeLocalFilePath(
        'file://${extFile.path}?width=250#sec',
      );
      expect(resolvedExt, equals(extFile.path));
      expect(File(resolvedExt).existsSync(), isTrue);

      // Legitimate trailing query/fragment stripping remains intact on missing paths
      expect(
        StorageService.normalizeLocalFilePath('/missing/diagram.png?width=300#sec'),
        equals('/missing/diagram.png'),
      );
      expect(
        StorageService.normalizeLocalFilePath(
            'file:///missing/image?1.png?width=250#top'),
        equals('/missing/image?1.png'),
      );

      // Full E2E backup -> wipe external cache -> restore for external image#1.png?width=250
      final extRef = 'file://${extFile.path}?width=250';
      await notesRepo.insertNote(Note(
        id: 'n_r1_ext_hash',
        userId: 'google_p0_3_user',
        title: 'External Hash Resized',
        content: '![ext]($extRef)',
        tags: const [],
        attachments: [
          {'id': 'att_r1', 'path': extRef}
        ],
        createdAt: DateTime.utc(2026, 7, 2),
        updatedAt: DateTime.utc(2026, 7, 2),
        colorValue: 0xFFFFFFFF,
      ));

      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(bkpRes.success, isTrue, reason: bkpRes.error);

      final db = await dbService.database;
      await db.delete('notes');
      cacheDir.deleteSync(recursive: true);

      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: bkpRes.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue, reason: restoreRes.error?.message);

      final resolvedAfterRestore = AttachmentUriResolver.resolveLocalPathSync(
        'attachment://image#1.png',
        docsDirPath: docsDir.path,
      );
      expect(File(resolvedAfterRestore).existsSync(), isTrue);
      expect(
        _sha256(File(resolvedAfterRestore).readAsBytesSync()),
        equals(_sha256(extBytes)),
      );
    });

    test(
        'R2. BackupSerializer.normalizeAttachmentUri avoids double percent-decoding (100%2525.png) and preserves literal % filenames',
        () async {
      final imagesDir = Directory(p.join(docsDir.path, 'images'))
        ..createSync(recursive: true);

      // Missing file:// URIs must decode at most ONCE regardless of docsDirPath presence
      for (final d in <String?>[null, docsDir.path]) {
        expect(
          BackupSerializer.normalizeAttachmentUri(
            'file:///missing/100%2525.png',
            docsDirPath: d,
          ),
          equals('attachment://100%25.png'),
        );
        expect(
          BackupSerializer.normalizeAttachmentUri(
            'file:///missing/100%2525.png?width=250#sec',
            docsDirPath: d,
          ),
          equals('attachment://100%25.png'),
        );
        expect(
          BackupSerializer.normalizeAttachmentUri(
            'file:///missing/100%2520ok.png',
            docsDirPath: d,
          ),
          equals('attachment://100%20ok.png'),
        );
        expect(
          BackupSerializer.normalizeAttachmentUri(
            'file:///missing/image%231.png',
            docsDirPath: d,
          ),
          equals('attachment://image#1.png'),
        );
        expect(
          BackupSerializer.normalizeAttachmentUri(
            'file:///missing/image%3F1.png',
            docsDirPath: d,
          ),
          equals('attachment://image?1.png'),
        );
        expect(
          BackupSerializer.normalizeAttachmentUri(
            '/missing/100%25.png',
            docsDirPath: d,
          ),
          equals('attachment://100%25.png'),
        );
      }

      // Existing literal '%' filename on disk ('100%25.png') survives Uri.file -> backup -> restore cleanly
      const literalName = '100%25.png';
      final literalBytes = _buildUniqueValidPng('literal_percent_25');
      final literalFile = File(p.join(imagesDir.path, literalName))
        ..writeAsBytesSync(literalBytes, flush: true);

      final uriForm = Uri.file(literalFile.path).toString();
      expect(uriForm, contains('100%2525.png'));
      expect(
        BackupSerializer.normalizeAttachmentUri(uriForm, docsDirPath: docsDir.path),
        equals('attachment://$literalName'),
      );
      expect(
        BackupSerializer.normalizeAttachmentUri('attachment://$literalName',
            docsDirPath: docsDir.path),
        equals('attachment://$literalName'),
      );

      await notesRepo.insertNote(Note(
        id: 'n_r2_literal_pct',
        userId: 'google_p0_3_user',
        title: 'Literal Percent Note',
        content: '![pct]($uriForm)',
        tags: const [],
        attachments: [
          {'id': 'att_pct', 'path': uriForm}
        ],
        createdAt: DateTime.utc(2026, 7, 2),
        updatedAt: DateTime.utc(2026, 7, 2),
        colorValue: 0xFFFFFFFF,
      ));

      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(bkpRes.success, isTrue, reason: bkpRes.error);

      final db = await dbService.database;
      await db.delete('notes');
      imagesDir.deleteSync(recursive: true);

      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: bkpRes.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue, reason: restoreRes.error?.message);

      final restoredNote = (await notesRepo.getNoteById('n_r2_literal_pct'))!;
      expect(restoredNote.content, equals('![pct](attachment://$literalName)'));
      final resolvedLiteral = File(
        AttachmentUriResolver.resolveLocalPathSync(
          'attachment://$literalName',
          docsDirPath: docsDir.path,
        ),
      );
      expect(resolvedLiteral.existsSync(), isTrue);
      expect(p.basename(resolvedLiteral.path), equals(literalName));
      expect(_sha256(resolvedLiteral.readAsBytesSync()),
          equals(_sha256(literalBytes)));
    });

    test(
        'R3. AttachmentUriResolver preserves dotted # and ? filenames (mr.x#1.png, v1.a?1.png, my.backup?1.png) while honoring ?width= and #fragment',
        () async {
      final dotHash = AttachmentUriResolver.parse('attachment://mr.x#1.png');
      expect(dotHash.cleanUri, equals('attachment://mr.x#1.png'));
      expect(dotHash.filename, equals('mr.x#1.png'));
      expect(dotHash.fragment, isNull);

      final dotHashResized =
          AttachmentUriResolver.parse('attachment://mr.x#1.png?width=240#sec');
      expect(dotHashResized.cleanUri, equals('attachment://mr.x#1.png'));
      expect(dotHashResized.filename, equals('mr.x#1.png'));
      expect(dotHashResized.width, equals(240.0));
      expect(dotHashResized.fragment, equals('sec'));

      final dotQ1 = AttachmentUriResolver.parse('attachment://v1.a?1.png');
      expect(dotQ1.cleanUri, equals('attachment://v1.a?1.png'));
      expect(dotQ1.filename, equals('v1.a?1.png'));
      expect(dotQ1.query, isNull);

      final dotQ2 = AttachmentUriResolver.parse('attachment://my.backup?1.png');
      expect(dotQ2.cleanUri, equals('attachment://my.backup?1.png'));
      expect(dotQ2.filename, equals('my.backup?1.png'));
      expect(dotQ2.query, isNull);

      final dotQ2Resized = AttachmentUriResolver.parse(
          'attachment://my.backup?1.png?width=180#hero');
      expect(dotQ2Resized.cleanUri, equals('attachment://my.backup?1.png'));
      expect(dotQ2Resized.filename, equals('my.backup?1.png'));
      expect(dotQ2Resized.width, equals(180.0));
      expect(dotQ2Resized.fragment, equals('hero'));

      // Legitimate ?width= and #fragment still parse properly even on unlisted extensions (.dat)
      final customExt =
          AttachmentUriResolver.parse('attachment://custom.dat?width=300#sec');
      expect(customExt.cleanUri, equals('attachment://custom.dat'));
      expect(customExt.width, equals(300.0));
      expect(customExt.fragment, equals('sec'));

      // End-to-end backup -> restore for mr.x#1.png on disk
      final imagesDir = Directory(p.join(docsDir.path, 'images'))
        ..createSync(recursive: true);
      final mrBytes = _buildUniqueValidPng('mr_x_hash');
      final mrFile = File(p.join(imagesDir.path, 'mr.x#1.png'))
        ..writeAsBytesSync(mrBytes, flush: true);

      await notesRepo.insertNote(Note(
        id: 'n_r3_mrx',
        userId: 'google_p0_3_user',
        title: 'Dotted Hash Note',
        content: '![mrx](file://${mrFile.path}?width=240)',
        tags: const [],
        attachments: [
          {'id': 'att_mrx', 'path': 'file://${mrFile.path}'}
        ],
        createdAt: DateTime.utc(2026, 7, 2),
        updatedAt: DateTime.utc(2026, 7, 2),
        colorValue: 0xFFFFFFFF,
      ));

      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(bkpRes.success, isTrue, reason: bkpRes.error);

      final db = await dbService.database;
      await db.delete('notes');
      imagesDir.deleteSync(recursive: true);

      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: bkpRes.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue, reason: restoreRes.error?.message);

      final resolvedMr = File(
        AttachmentUriResolver.resolveLocalPathSync(
          'attachment://mr.x#1.png?width=240',
          docsDirPath: docsDir.path,
        ),
      );
      expect(resolvedMr.existsSync(), isTrue);
      expect(p.basename(resolvedMr.path), equals('mr.x#1.png'));
      expect(_sha256(resolvedMr.readAsBytesSync()), equals(_sha256(mrBytes)));
    });

    test(
        'R4a. BackupEngine prevents case-only basename overwrites (Photo.png vs photo.png) and preserves both distinct files across restore',
        () async {
      final dirUpper = Directory(p.join(externalDir.path, 'dir_upper'))
        ..createSync(recursive: true);
      final dirLower = Directory(p.join(externalDir.path, 'dir_lower'))
        ..createSync(recursive: true);
      final dirSharedLower = Directory(p.join(externalDir.path, 'dir_shared'))
        ..createSync(recursive: true);

      final upperBytes = _buildUniqueValidPng('case_upper_photo');
      final lowerBytes = _buildUniqueValidPng('case_lower_photo');
      final sharedBytes = _buildUniqueValidPng('case_shared_identical');

      final fUpper = File(p.join(dirUpper.path, 'Photo.png'))
        ..writeAsBytesSync(upperBytes, flush: true);
      final fLower = File(p.join(dirLower.path, 'photo.png'))
        ..writeAsBytesSync(lowerBytes, flush: true);
      final fSharedUpper = File(p.join(dirUpper.path, 'SameCase.png'))
        ..writeAsBytesSync(sharedBytes, flush: true);
      final fSharedLower = File(p.join(dirSharedLower.path, 'samecase.png'))
        ..writeAsBytesSync(sharedBytes, flush: true);

      await notesRepo.insertNote(Note(
        id: 'n_case_upper',
        userId: 'google_p0_3_user',
        title: 'Upper Photo',
        content: '![u](${fUpper.path})\n![su](${fSharedUpper.path})',
        tags: const [],
        attachments: [
          {'id': 'cu', 'path': fUpper.path},
          {'id': 'su', 'path': fSharedUpper.path},
        ],
        createdAt: DateTime.utc(2026, 7, 2, 10, 0),
        updatedAt: DateTime.utc(2026, 7, 2, 10, 0),
        colorValue: 0xFFFFFFFF,
      ));
      await notesRepo.insertNote(Note(
        id: 'n_case_lower',
        userId: 'google_p0_3_user',
        title: 'Lower photo',
        content: '![l](${fLower.path})\n![sl](${fSharedLower.path})',
        tags: const [],
        attachments: [
          {'id': 'cl', 'path': fLower.path},
          {'id': 'sl', 'path': fSharedLower.path},
        ],
        createdAt: DateTime.utc(2026, 7, 2, 10, 1),
        updatedAt: DateTime.utc(2026, 7, 2, 10, 1),
        colorValue: 0xFFFFFFFF,
      ));

      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(bkpRes.success, isTrue, reason: bkpRes.error);

      final entries =
          ZipDecoder.decode(File(bkpRes.filePath!).readAsBytesSync());
      final attNames = entries
          .where((e) => e.name.startsWith('attachments/'))
          .map((e) => e.name)
          .toList();
      // DB query orders notes by updatedAt DESC (n_case_lower first -> photo.png & samecase.png;
      // n_case_upper second -> Photo_2.png & deduplicated samecase.png).
      expect(attNames.length, equals(3), reason: 'Entries: $attNames');
      expect(attNames, containsAll([
        'attachments/photo.png',
        'attachments/Photo_2.png',
        'attachments/samecase.png',
      ]));

      final db = await dbService.database;
      await db.delete('notes');
      externalDir.deleteSync(recursive: true);

      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: bkpRes.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue, reason: restoreRes.error?.message);

      final restoredUpper = (await notesRepo.getNoteById('n_case_upper'))!;
      final restoredLower = (await notesRepo.getNoteById('n_case_lower'))!;
      final imgsUpper = AttachmentUriResolver.findMarkdownImages(restoredUpper.content);
      final imgsLower = AttachmentUriResolver.findMarkdownImages(restoredLower.content);

      expect(imgsLower[0].destination, equals('attachment://photo.png'));
      expect(imgsUpper[0].destination, equals('attachment://Photo_2.png'));
      expect(imgsUpper[1].destination, equals('attachment://samecase.png'));
      expect(imgsLower[1].destination, equals('attachment://samecase.png'));

      final outUpper = File(AttachmentUriResolver.resolveLocalPathSync(
        imgsUpper[0].destination,
        docsDirPath: docsDir.path,
      ));
      final outLower = File(AttachmentUriResolver.resolveLocalPathSync(
        imgsLower[0].destination,
        docsDirPath: docsDir.path,
      ));
      final outShared = File(AttachmentUriResolver.resolveLocalPathSync(
        imgsLower[1].destination,
        docsDirPath: docsDir.path,
      ));
      expect(_sha256(outUpper.readAsBytesSync()), equals(_sha256(upperBytes)));
      expect(_sha256(outLower.readAsBytesSync()), equals(_sha256(lowerBytes)));
      expect(_sha256(outShared.readAsBytesSync()), equals(_sha256(sharedBytes)));
    });

    test(
        'R4b. Same-note duplicate basename with different bytes preserves both images distinctly across backup & restore',
        () async {
      final dir1 = Directory(p.join(externalDir.path, 'same_note_a'))
        ..createSync(recursive: true);
      final dir2 = Directory(p.join(externalDir.path, 'same_note_b'))
        ..createSync(recursive: true);

      final bytes1 = _buildUniqueValidPng('same_note_first');
      final bytes2 = _buildUniqueValidPng('same_note_second');
      final file1 = File(p.join(dir1.path, 'snap.png'))
        ..writeAsBytesSync(bytes1, flush: true);
      final file2 = File(p.join(dir2.path, 'snap.png'))
        ..writeAsBytesSync(bytes2, flush: true);

      await notesRepo.insertNote(Note(
        id: 'n_same_note_col',
        userId: 'google_p0_3_user',
        title: 'Same Note Two Dirs',
        content: 'First ![one](${file1.path}) Second ![two](${file2.path})',
        tags: const [],
        attachments: [
          {'id': 'snc1', 'path': file1.path},
          {'id': 'snc2', 'path': file2.path},
        ],
        createdAt: DateTime.utc(2026, 7, 2, 11, 0),
        updatedAt: DateTime.utc(2026, 7, 2, 11, 0),
        colorValue: 0xFFFFFFFF,
      ));

      final bkpRes = await backupEngine.createBackup(
        customBackupDir: backupDir,
        customDocumentsDir: docsDir,
      );
      expect(bkpRes.success, isTrue, reason: bkpRes.error);

      final db = await dbService.database;
      await db.delete('notes');
      externalDir.deleteSync(recursive: true);

      final restoreRes = await restoreEngine.restoreFromBackup(
        backupFilePath: bkpRes.filePath!,
        customDocumentsDir: docsDir,
      );
      expect(restoreRes.success, isTrue, reason: restoreRes.error?.message);

      final restored = (await notesRepo.getNoteById('n_same_note_col'))!;
      final imgs = AttachmentUriResolver.findMarkdownImages(restored.content);
      expect(imgs.length, equals(2));
      expect(imgs[0].destination, equals('attachment://snap.png'));
      expect(imgs[1].destination, equals('attachment://snap_2.png'));
      expect(restored.attachments[0]['path'], equals('attachment://snap.png'));
      expect(restored.attachments[1]['path'], equals('attachment://snap_2.png'));

      final f1 = File(AttachmentUriResolver.resolveLocalPathSync(
        imgs[0].destination,
        docsDirPath: docsDir.path,
      ));
      final f2 = File(AttachmentUriResolver.resolveLocalPathSync(
        imgs[1].destination,
        docsDirPath: docsDir.path,
      ));
      expect(_sha256(f1.readAsBytesSync()), equals(_sha256(bytes1)));
      expect(_sha256(f2.readAsBytesSync()), equals(_sha256(bytes2)));
    });

    test(
        'R5. BackupValidator rejects multi-segment attachment://sub/missing.png even when attachments/missing.png exists at archive root',
        () async {
      final pngRoot = _buildUniqueValidPng('root_only_missing_trap');
      final folder = Folder(
        id: 'f_r5',
        name: 'Validator Strictness',
        createdAt: DateTime.utc(2026, 7, 2),
      );
      final note = Note(
        id: 'n_r5_sub',
        userId: 'google_p0_3_user',
        title: 'Subdir Missing Ref',
        content: '![bad](attachment://sub/missing.png)',
        tags: const [],
        attachments: const [
          {'id': 'att_r5', 'path': 'attachment://sub/missing.png'}
        ],
        folderId: folder.id,
        createdAt: DateTime.utc(2026, 7, 2),
        updatedAt: DateTime.utc(2026, 7, 2),
        colorValue: 0xFFFFFFFF,
      );

      final foldersJson = BackupSerializer.serializeFolders([folder]);
      final notesJson = BackupSerializer.serializeNotes([note]);
      final tasksJson = BackupSerializer.serializeTasks(const []);
      final checksums = {
        BackupFormat.foldersDataFileName:
            BackupIntegrity.sha256String(foldersJson),
        BackupFormat.notesDataFileName: BackupIntegrity.sha256String(notesJson),
        BackupFormat.tasksDataFileName: BackupIntegrity.sha256String(tasksJson),
        'attachments/missing.png': BackupIntegrity.sha256Bytes(pngRoot),
      };
      final m = BackupManifest(
        backupId: 'bkp_r5_subdir_missing',
        createdAt: DateTime.utc(2026, 7, 2),
        identity: BackupManifestIdentity(
          provider: 'google',
          providerUserIdHash: BackupIntegrity.sha256String('google_p0_3_user'),
          email: 'p03@quicknotes.app',
        ),
        contents: BackupContentCounts(
            folders: 1, notes: 1, tasks: 0, attachments: 1),
        checksums: checksums,
      );
      checksums['manifest'] = m.computeManifestChecksum();
      final finalManifest = BackupManifest(
        backupId: m.backupId,
        createdAt: m.createdAt,
        identity: m.identity,
        contents: m.contents,
        checksums: checksums,
      );

      final zipBytes = ZipEncoder.encode([
        ZipInputEntry(
            name: BackupFormat.manifestFileName,
            bytes: utf8.encode(finalManifest.toJsonString())),
        ZipInputEntry(
            name: BackupFormat.foldersDataFileName,
            bytes: utf8.encode(foldersJson)),
        ZipInputEntry(
            name: BackupFormat.notesDataFileName,
            bytes: utf8.encode(notesJson)),
        ZipInputEntry(
            name: BackupFormat.tasksDataFileName,
            bytes: utf8.encode(tasksJson)),
        ZipInputEntry(name: 'attachments/missing.png', bytes: pngRoot),
      ]);

      final validation = await BackupValidator.validate(
        archiveInput: BackupArchiveInput.fromZipBytes(zipBytes),
      );
      expect(validation.isValid, isFalse);
      expect(
        validation.errors.any(
          (e) =>
              e.type == BackupValidationErrorType.invalidAttachmentReference &&
              e.targetPath == 'attachments/sub/missing.png',
        ),
        isTrue,
        reason: 'Errors were: ${validation.errors}',
      );
    });
  });
}

File? resolveSyncFileProvider(String rawUri, {String? docsDirPath}) {
  final path =
      AttachmentUriResolver.resolveLocalPathSync(rawUri, docsDirPath: docsDirPath);
  if (path.isEmpty) return null;
  final file = File(path);
  return file.existsSync() ? file : null;
}
