import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:quick_notes/core/legal_documents.dart';
import 'package:quick_notes/providers/settings_provider.dart';
import 'package:quick_notes/views/screens/legal_document_screen.dart';
import 'package:quick_notes/views/screens/login_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Widget buildTestApp() {
    return ChangeNotifierProvider<SettingsProvider>(
      create: (_) => SettingsProvider(),
      child: const MaterialApp(
        home: LoginScreen(),
      ),
    );
  }

  group('Phase 2D — LoginScreen legal links & shared LegalDocuments', () {
    testWidgets('displays auth buttons and tappable Terms & Privacy links',
        (tester) async {
      await tester.pumpWidget(buildTestApp());
      await tester.pumpAndSettle();

      expect(find.text('Continue with Google'), findsOneWidget);
      expect(find.text('Continue Offline'), findsOneWidget);
      expect(find.text('Terms of Service'), findsOneWidget);
      expect(find.text('Privacy Policy'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('tapping Terms of Service opens LegalDocumentScreen with shared content',
        (tester) async {
      await tester.pumpWidget(buildTestApp());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Terms of Service'));
      await tester.pumpAndSettle();

      final screen = tester.widget<LegalDocumentScreen>(
        find.byType(LegalDocumentScreen),
      );
      expect(screen.title, equals(LegalDocuments.termsOfServiceTitle));
      expect(screen.markdownContent, equals(LegalDocuments.termsOfServiceMarkdown));
      expect(screen.markdownContent, contains(LegalDocuments.supportEmail));
    });

    testWidgets('tapping Privacy Policy opens LegalDocumentScreen with shared content',
        (tester) async {
      await tester.pumpWidget(buildTestApp());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Privacy Policy'));
      await tester.pumpAndSettle();

      final screen = tester.widget<LegalDocumentScreen>(
        find.byType(LegalDocumentScreen),
      );
      expect(screen.title, equals(LegalDocuments.privacyPolicyTitle));
      expect(screen.markdownContent, equals(LegalDocuments.privacyPolicyMarkdown));
      expect(screen.markdownContent, contains(LegalDocuments.supportEmail));
      expect(screen.markdownContent, contains('Google Drive'));
      expect(screen.markdownContent, contains('drive.file'));
      expect(screen.markdownContent, contains('Cloudflare Workers'));
      expect(screen.markdownContent, contains('SHA-256'));
      expect(screen.markdownContent, contains('not** encrypted'));
    });

    test('FAQ removes misleading claims and reflects verified architecture', () {
      expect(LegalDocuments.faqMarkdown,
          isNot(contains('secure SQLite database')));
      expect(LegalDocuments.faqMarkdown,
          isNot(contains('securely encrypted before being uploaded')));
      expect(LegalDocuments.faqMarkdown, contains('Google Drive'));
      expect(LegalDocuments.faqMarkdown, contains('SHA-256'));
      expect(LegalDocuments.faqMarkdown, contains(LegalDocuments.supportEmail));
    });
  });
}
