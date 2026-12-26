import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_notes/premium/premium_purchase_success_dialog.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Phase 2F.2A.2 — Premium Order ID visibility', () {
    testWidgets('displays Order ID and copies exact value to clipboard',
        (tester) async {
      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          final args = call.arguments as Map<dynamic, dynamic>;
          copiedText = args['text'] as String?;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      const orderId = 'GPA.3381-4920-1122-99887';
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: PremiumPurchaseSuccessDialog(transactionId: orderId),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Order ID'), findsOneWidget);
      expect(find.text(orderId), findsOneWidget);
      expect(find.byKey(const Key('copy_order_id_button')), findsOneWidget);

      await tester.tap(find.byKey(const Key('copy_order_id_button')));
      await tester.pumpAndSettle();

      expect(copiedText, equals(orderId));
      expect(find.byIcon(Icons.check_rounded), findsOneWidget);
    });

    testWidgets('hides Order ID cleanly when transactionId is null',
        (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: PremiumPurchaseSuccessDialog(transactionId: null),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text("You're Premium!"), findsOneWidget);
      expect(find.text("Let's go"), findsOneWidget);
      expect(find.text('Order ID'), findsNothing);
      expect(find.byKey(const Key('copy_order_id_button')), findsNothing);
    });

    testWidgets('hides Order ID cleanly when transactionId is whitespace',
        (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: PremiumPurchaseSuccessDialog(transactionId: '   '),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text("You're Premium!"), findsOneWidget);
      expect(find.text("Let's go"), findsOneWidget);
      expect(find.text('Order ID'), findsNothing);
      expect(find.byKey(const Key('copy_order_id_button')), findsNothing);
    });
  });
}
