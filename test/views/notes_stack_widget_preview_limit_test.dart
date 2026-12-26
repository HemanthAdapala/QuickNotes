import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/premium/premium.dart';
import 'package:quick_notes/providers/notes_provider.dart';
import 'package:quick_notes/providers/settings_provider.dart';
import 'package:quick_notes/providers/tasks_provider.dart';
import 'package:quick_notes/views/screens/search_screen.dart';
import 'package:quick_notes/views/widgets/note_widget_preview_formatter.dart';
import 'package:quick_notes/views/widgets/notes_stack_widget.dart';
import 'package:quick_notes/views/widgets/search_note_card.dart';

class _TestNotesProvider extends NotesProvider {
  final List<Note> _testNotes = [];

  @override
  List<Folder> get folders => const [];

  @override
  List<Note> get allActiveNotes => _testNotes;

  void setTestNotes(List<Note> notes) {
    _testNotes
      ..clear()
      ..addAll(notes);
    notifyListeners();
  }
}

class _TestTasksProvider extends TasksProvider {
  @override
  List<TaskItem> get tasks => const [];
}

Note _buildNote({
  String id = 'note-preview-1',
  String title = 'Preview Limit Note',
  required String content,
  String? previewText,
}) {
  return Note(
    id: id,
    title: title,
    content: content,
    previewText: previewText,
    tags: const [],
    attachments: const [],
    colorValue: 0,
    createdAt: DateTime(2026, 6, 1, 9, 0),
    updatedAt: DateTime(2026, 6, 1, 9, 0),
  );
}

Widget _wrapNoteStack(Note note) {
  return MaterialApp(
    home: Scaffold(
      body: Center(
        child: NotesStackWidget(
          notes: [note],
          onEdit: (_) {},
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async => '.',
    );
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('formatNoteWidgetPreview unit behavior', () {
    test('1. Preview shorter than 250 characters is returned unmodified', () {
      final short80 = 'A' * 80;
      final short249 = 'B' * 249;

      expect(formatNoteWidgetPreview(short80), equals(short80));
      expect(formatNoteWidgetPreview(short80), isNot(contains('… More')));
      expect(formatNoteWidgetPreview(short249), equals(short249));
      expect(formatNoteWidgetPreview(short249), isNot(contains('… More')));
    });

    test('2. Preview exactly 250 characters is returned unmodified', () {
      final exact250 = 'C' * 250;

      final result = formatNoteWidgetPreview(exact250);
      expect(result, equals(exact250));
      expect(result.characters.length, equals(250));
      expect(result, isNot(contains('… More')));
    });

    test('3. Preview exceeding 250 characters (251) appends … More', () {
      final prefix250 = 'D' * 250;
      final text251 = '${prefix250}Z';

      final result = formatNoteWidgetPreview(text251);
      expect(result, equals('$prefix250… More'));
      expect(result.endsWith('… More'), isTrue);
    });

    test('4. Very long preview (500 and 2000 chars) keeps first 250 + … More',
        () {
      final text500 = List.generate(500, (i) => '${i % 10}').join();
      final result500 = formatNoteWidgetPreview(text500);
      expect(
        result500,
        equals('${text500.substring(0, 250)}… More'),
      );

      final text2000 = 'X' * 2000;
      final result2000 = formatNoteWidgetPreview(text2000);
      expect(result2000, equals('${'X' * 250}… More'));
    });

    test('5. Emoji and Unicode grapheme clusters near boundary are not split',
        () {
      // Surrogate-pair emoji (2 UTF-16 code units, 1 grapheme cluster).
      final exactly250WithEmoji = '${'a' * 249}😀';
      expect(exactly250WithEmoji.length, equals(251));
      expect(exactly250WithEmoji.characters.length, equals(250));
      expect(
        formatNoteWidgetPreview(exactly250WithEmoji),
        equals(exactly250WithEmoji),
      );
      expect(
        formatNoteWidgetPreview(exactly250WithEmoji),
        isNot(contains('… More')),
      );

      // ZWJ family emoji (11 UTF-16 code units, 1 grapheme cluster).
      const familyEmoji = '👨‍👩‍👧‍👦';
      final exactly250WithZwj = '${'a' * 249}$familyEmoji';
      expect(exactly250WithZwj.characters.length, equals(250));
      expect(
        formatNoteWidgetPreview(exactly250WithZwj),
        equals(exactly250WithZwj),
      );

      // 251 graphemes with ZWJ emoji at position 250 -> keeps emoji whole.
      final text251WithZwj = '${'a' * 249}$familyEmoji!';
      expect(text251WithZwj.characters.length, equals(251));
      expect(
        formatNoteWidgetPreview(text251WithZwj),
        equals('${'a' * 249}$familyEmoji… More'),
      );

      // 250 emojis (500 UTF-16 code units) -> not truncated.
      final emojis250 = '😀' * 250;
      expect(emojis250.length, equals(500));
      expect(emojis250.characters.length, equals(250));
      expect(formatNoteWidgetPreview(emojis250), equals(emojis250));

      // 255 emojis -> first 250 emojis + … More.
      final emojis255 = '😀' * 255;
      expect(
        formatNoteWidgetPreview(emojis255),
        equals('${'😀' * 250}… More'),
      );
    });

    test('6. Combining characters near boundary are never split', () {
      // 'e' + U+0301 COMBINING ACUTE ACCENT = 1 grapheme cluster, 2 code units.
      const combiningE = 'e\u0301';
      final exactly250Combining = '${'b' * 249}$combiningE';
      expect(exactly250Combining.length, equals(251));
      expect(exactly250Combining.characters.length, equals(250));
      expect(
        formatNoteWidgetPreview(exactly250Combining),
        equals(exactly250Combining),
      );

      // 251st grapheme follows combining char at 250 -> keeps combining cluster whole.
      final text251Combining = '${'b' * 249}${combiningE}tail';
      expect(
        formatNoteWidgetPreview(text251Combining),
        equals('${'b' * 249}$combiningE… More'),
      );

      // Combining char starts at 251st grapheme -> excluded cleanly.
      final textCombiningAt251 = '${'b' * 250}$combiningE';
      expect(textCombiningAt251.characters.length, equals(251));
      expect(
        formatNoteWidgetPreview(textCombiningAt251),
        equals('${'b' * 250}… More'),
      );
    });

    test('7. Empty preview returns empty string without indicator', () {
      expect(formatNoteWidgetPreview(''), equals(''));
    });
  });

  group('NotesStackWidget 250-character preview limit widget tests', () {
    testWidgets('1 & 2. Renders <= 250 characters without … More',
        (tester) async {
      final text80 = 'S' * 80;
      await tester.pumpWidget(_wrapNoteStack(_buildNote(content: text80)));
      await tester.pumpAndSettle();

      expect(find.text(text80), findsOneWidget);
      expect(find.textContaining('… More'), findsNothing);

      final text250 = 'E' * 250;
      await tester.pumpWidget(
        _wrapNoteStack(_buildNote(id: 'note-250', content: text250)),
      );
      await tester.pumpAndSettle();

      expect(find.text(text250), findsOneWidget);
      expect(find.textContaining('… More'), findsNothing);
    });

    testWidgets(
        '3, 4, 8 & 9. Renders 250 chars + … More for >250 chars while keeping source Note unchanged',
        (tester) async {
      final longContent = '${'L' * 250}TRAILING_UNSHOWN_CONTENT_500_${'M' * 220}';
      final note = _buildNote(content: longContent);

      await tester.pumpWidget(_wrapNoteStack(note));
      await tester.pumpAndSettle();

      final expectedDisplay = '${'L' * 250}… More';
      expect(find.text(expectedDisplay), findsOneWidget);
      expect(find.textContaining('TRAILING_UNSHOWN_CONTENT_500'), findsNothing);

      // Original source content and stored previewText remain untouched.
      expect(note.content, equals(longContent));
      expect(note.previewText, equals(longContent));
      expect(note.previewText, isNot(contains('… More')));
    });

    testWidgets(
        '5 & 6. Renders Unicode emoji and combining characters accurately at 250 boundary',
        (tester) async {
      const familyEmoji = '👨‍👩‍👧‍👦';
      const combiningE = 'e\u0301';
      final unicodeContent = '${'u' * 248}$combiningE${familyEmoji}OVERFLOW';
      final note = _buildNote(id: 'note-unicode', content: unicodeContent);

      await tester.pumpWidget(_wrapNoteStack(note));
      await tester.pumpAndSettle();

      final expectedDisplay = '${'u' * 248}$combiningE$familyEmoji… More';
      expect(find.text(expectedDisplay), findsOneWidget);
      expect(find.textContaining('OVERFLOW'), findsNothing);
      expect(note.content, equals(unicodeContent));
    });

    testWidgets('7. Empty preview renders placeholder without … More',
        (tester) async {
      final emptyNote = _buildNote(id: 'note-empty', content: '');

      await tester.pumpWidget(_wrapNoteStack(emptyNote));
      await tester.pumpAndSettle();

      expect(find.text('No additional text'), findsOneWidget);
      expect(find.textContaining('… More'), findsNothing);
    });

    testWidgets(
        '10. Global Search and SearchNoteCard remain unchanged for >250-char notes',
        (tester) async {
      const tailToken = 'SEARCHABLE_TAIL_TOKEN_350';
      final longBody = '${'P' * 300} $tailToken ${'Q' * 100}';
      final note = _buildNote(
        id: 'note-search-unchanged',
        title: 'Long Searchable Note',
        content: longBody,
      );

      // Verify SearchNoteCard directly receives and renders full previewText without … More.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SearchNoteCard(
              note: note,
              query: tailToken,
              onTap: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final richTexts =
          tester.widgetList<RichText>(find.byType(RichText)).toList();
      final bodyRichText = richTexts.last;
      final renderedPlainText = bodyRichText.text.toPlainText();
      expect(renderedPlainText, equals(longBody));
      expect(renderedPlainText, contains(tailToken));
      expect(renderedPlainText, isNot(contains('… More')));

      // Verify SearchScreen discovers the token beyond 250 characters.
      final notesProvider = _TestNotesProvider()..setTestNotes([note]);
      final tasksProvider = _TestTasksProvider();
      final settingsProvider = SettingsProvider();
      final entitlement = PremiumEntitlementManager();

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<NotesProvider>.value(value: notesProvider),
            ChangeNotifierProvider<TasksProvider>.value(value: tasksProvider),
            ChangeNotifierProvider<SettingsProvider>.value(
                value: settingsProvider),
            ChangeNotifierProvider<PremiumEntitlementManager>.value(
                value: entitlement),
            ProxyProvider<PremiumEntitlementManager, FeatureAccess>(
              update: (_, m, __) => DefaultFeatureAccess(m),
            ),
          ],
          child: const MaterialApp(home: SearchScreen()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      await tester.enterText(
        find.descendant(
          of: find.byType(SearchScreen),
          matching: find.byType(TextField),
        ),
        tailToken,
      );
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(SearchNoteCard), findsOneWidget);
      final searchCardRichTexts = tester
          .widgetList<RichText>(
            find.descendant(
              of: find.byType(SearchNoteCard),
              matching: find.byType(RichText),
            ),
          )
          .toList();
      expect(searchCardRichTexts.last.text.toPlainText(), equals(longBody));
      expect(
        searchCardRichTexts.last.text.toPlainText(),
        isNot(contains('… More')),
      );
    });
  });
}
