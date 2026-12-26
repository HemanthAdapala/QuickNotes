import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:quick_notes/premium/crypto/ed25519.dart';
import 'package:quick_notes/premium/premium.dart';

/// Test double for [InAppPurchase] plugin
class Bug002FakeInAppPurchase implements InAppPurchase {
  bool isAvailableResult = true;
  List<ProductDetails> productsToReturn = [];
  bool completePurchaseThrows = false;
  List<PurchaseDetails> completedPurchases = [];
  bool restorePurchasesCalled = false;

  final StreamController<List<PurchaseDetails>> _purchaseStreamController =
      StreamController<List<PurchaseDetails>>.broadcast();

  @override
  Stream<List<PurchaseDetails>> get purchaseStream =>
      _purchaseStreamController.stream;

  void emitPurchases(List<PurchaseDetails> purchases) {
    _purchaseStreamController.add(purchases);
  }

  @override
  Future<bool> isAvailable() async => isAvailableResult;

  @override
  Future<String> countryCode() async => 'US';

  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> identifiers) async {
    return ProductDetailsResponse(
      productDetails: productsToReturn,
      notFoundIDs: [],
    );
  }

  @override
  Future<bool> buyNonConsumable({required PurchaseParam purchaseParam}) async => true;

  @override
  Future<bool> buyConsumable({
    required PurchaseParam purchaseParam,
    bool autoConsume = true,
  }) async => false;

  @override
  Future<void> restorePurchases({String? applicationUserName}) async {
    restorePurchasesCalled = true;
  }

  @override
  Future<void> completePurchase(PurchaseDetails purchase) async {
    if (completePurchaseThrows) {
      throw Exception('Store network timeout during transaction acknowledgement');
    }
    completedPurchases.add(purchase);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Controllable in-memory storage double supporting simulated failures
class ControllableSecureStorage extends Fake implements FlutterSecureStorage {
  final Map<String, String> _data = {};
  bool failNextWrite = false;
  bool failAllWrites = false;
  final Set<String> failKeys = <String>{};

  ControllableSecureStorage([Map<String, String>? initial]) {
    if (initial != null) {
      _data.addAll(initial);
    }
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failNextWrite || failAllWrites || failKeys.contains(key)) {
      failNextWrite = false;
      throw Exception('Simulated secure storage write failure (disk full / permission denied)');
    }
    if (value != null) {
      _data[key] = value;
    } else {
      _data.remove(key);
    }
  }

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _data[key];

  @override
  Future<bool> containsKey({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _data.containsKey(key);

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    _data.remove(key);
  }

  @override
  Future<void> deleteAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    _data.clear();
  }

  @override
  Future<Map<String, String>> readAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => Map.unmodifiable(_data);
}

/// Helper to create fake [PurchaseDetails]
PurchaseDetails testPurchase({
  required String productID,
  required PurchaseStatus status,
  String purchaseID = 'tx_default_123',
  String transactionDate = '2026-10-27T12:00:00Z',
  bool pendingCompletePurchase = true,
  IAPError? error,
}) {
  final purchase = PurchaseDetails(
    purchaseID: purchaseID,
    productID: productID,
    verificationData: PurchaseVerificationData(
      localVerificationData: 'local_$purchaseID',
      serverVerificationData: 'server_$purchaseID',
      source: 'test',
    ),
    transactionDate: transactionDate,
    status: status,
  );
  purchase.pendingCompletePurchase = pendingCompletePurchase;
  purchase.error = error;
  return purchase;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('BUG-002 Phase 1: Purchase-Flow Correctness & Reliability Tests', () {
    late Bug002FakeInAppPurchase fakeIap;
    late ControllableSecureStorage storage;
    late PremiumEntitlementManager entitlementManager;
    late InAppPurchaseProvider provider;

    setUp(() async {
      fakeIap = Bug002FakeInAppPurchase();
      storage = ControllableSecureStorage();
      SharedPreferences.setMockInitialValues({});

      fakeIap.productsToReturn = [
        ProductDetails(
          id: premiumLifetimeProductId,
          title: 'QuickNotes Premium Lifetime',
          description: 'Lifetime access to all premium features',
          price: r'$4.99',
          rawPrice: 4.99,
          currencyCode: 'USD',
        ),
      ];

      entitlementManager = PremiumEntitlementManager(secureStorage: storage);
      await entitlementManager.initialize();

      provider = InAppPurchaseProvider(
        inAppPurchase: fakeIap,
        entitlementManager: entitlementManager,
        secureStorage: storage,
        restoreTimeoutDuration: const Duration(milliseconds: 50),
      );
      await provider.initialize();
    });

    tearDown(() {
      provider.dispose();
      entitlementManager.dispose();
    });

    test('1. Verified purchase + successful persistence → Premium active and one success event', () async {
      final stateUpdates = <PurchaseStateUpdate>[];
      final sub = provider.stateStream.listen(stateUpdates.add);

      expect(entitlementManager.isPremiumActive, isFalse);

      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: 'tx_success_001',
      );

      fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      // Entitlement must be active and correctly configured
      expect(entitlementManager.isPremiumActive, isTrue);
      expect(entitlementManager.currentEntitlement.transactionReference, equals('tx_success_001'));

      // Provider current state must be success
      expect(provider.currentState.status, equals(PurchaseActionStatus.success));

      // Exactly ONE success event emitted
      final successEvents = stateUpdates.where((s) => s.status == PurchaseActionStatus.success).toList();
      expect(successEvents.length, equals(1));

      // Transaction must be acknowledged/completed in store
      expect(fakeIap.completedPurchases, contains(purchase));

      await sub.cancel();
    });

    test('2. Definitively rejected verification → no new entitlement and no success event', () async {
      final stateUpdates = <PurchaseStateUpdate>[];
      final sub = provider.stateStream.listen(stateUpdates.add);

      final invalidPurchase = testPurchase(
        productID: 'unauthorized_hacked_product_id',
        status: PurchaseStatus.purchased,
        purchaseID: 'tx_rejected_002',
      );

      fakeIap.emitPurchases([invalidPurchase]);
      await pumpEventQueue();

      expect(entitlementManager.isPremiumActive, isFalse);
      expect(provider.currentState.status, equals(PurchaseActionStatus.error));
      expect(stateUpdates.any((s) => s.status == PurchaseActionStatus.success), isFalse);

      await sub.cancel();
    });

    test('3. Temporary verification failure → recoverable state, no success event, uncompleted transaction', () async {
      provider.dispose();

      final stateUpdates = <PurchaseStateUpdate>[];
      final mockFailingVerifier = _TemporaryFailingPurchaseVerifier();
      final failingProvider = InAppPurchaseProvider(
        inAppPurchase: fakeIap,
        verifier: mockFailingVerifier,
        entitlementManager: entitlementManager,
        secureStorage: storage,
      );
      final sub = failingProvider.stateStream.listen(stateUpdates.add);
      await failingProvider.initialize();

      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: 'tx_network_fail_003',
        pendingCompletePurchase: true,
      );

      fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      // Must NOT grant entitlement
      expect(entitlementManager.isPremiumActive, isFalse);
      // Must NOT emit success
      expect(failingProvider.currentState.status, equals(PurchaseActionStatus.error));
      expect(stateUpdates.any((s) => s.status == PurchaseActionStatus.success), isFalse);

      // CRITICAL: Must NOT complete the transaction prematurely so Google Play can redeliver it on retry!
      expect(fakeIap.completedPurchases.contains(purchase), isFalse);

      failingProvider.dispose();
      await sub.cancel();
    });

    test('4. Entitlement persistence failure → no success event and safe retry behavior', () async {
      final stateUpdates = <PurchaseStateUpdate>[];
      final sub = provider.stateStream.listen(stateUpdates.add);

      // Inject simulated storage failure
      storage.failAllWrites = true;

      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: 'tx_persist_fail_004',
      );

      fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      // Persistence failed: Premium must NOT be active
      expect(entitlementManager.isPremiumActive, isFalse);
      expect(provider.currentState.status, equals(PurchaseActionStatus.error));
      expect(provider.currentState.errorMessage, contains('Failed to safely record Premium'));
      expect(stateUpdates.any((s) => s.status == PurchaseActionStatus.success), isFalse);

      // Must NOT acknowledge in store while local persistence is failed
      expect(fakeIap.completedPurchases.contains(purchase), isFalse);

      // Now simulate storage recovery
      storage.failAllWrites = false;

      // Safe retry with same transaction
      fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      // Retry succeeds cleanly
      expect(entitlementManager.isPremiumActive, isTrue);
      expect(provider.currentState.status, equals(PurchaseActionStatus.success));
      expect(fakeIap.completedPurchases, contains(purchase));

      await sub.cancel();
    });

    test('5. Duplicate callback during in-flight processing → one processing outcome', () async {
      provider.dispose();

      final stateUpdates = <PurchaseStateUpdate>[];
      final delayedVerifier = _DelayedPurchaseVerifier();
      final inFlightProvider = InAppPurchaseProvider(
        inAppPurchase: fakeIap,
        verifier: delayedVerifier,
        entitlementManager: entitlementManager,
        secureStorage: storage,
      );
      final sub = inFlightProvider.stateStream.listen(stateUpdates.add);
      await inFlightProvider.initialize();

      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: 'tx_inflight_005',
      );

      // First emission starts async verification
      fakeIap.emitPurchases([purchase]);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Duplicate second emission arrives while first is still in-flight
      fakeIap.emitPurchases([purchase]);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Complete the pending verifier
      delayedVerifier.completer.complete(
        PremiumEntitlement.active(
          productId: premiumLifetimeProductId,
          transactionReference: 'tx_inflight_005',
        ),
      );
      await pumpEventQueue();

      // Entitlement is active
      expect(entitlementManager.isPremiumActive, isTrue);
      expect(inFlightProvider.currentState.status, equals(PurchaseActionStatus.success));

      // Verifier was called only once despite duplicate concurrent callbacks
      expect(delayedVerifier.callCount, equals(1));

      // Only one success state emitted
      final successEvents = stateUpdates.where((s) => s.status == PurchaseActionStatus.success).toList();
      expect(successEvents.length, equals(1));

      inFlightProvider.dispose();
      await sub.cancel();
    });

    test('6. Replayed callback after successful processing → no duplicate entitlement or success event', () async {
      final stateUpdates = <PurchaseStateUpdate>[];
      final sub = provider.stateStream.listen(stateUpdates.add);

      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: 'tx_replay_006',
      );

      // Initial processing
      fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();
      expect(entitlementManager.isPremiumActive, isTrue);
      expect(stateUpdates.where((s) => s.status == PurchaseActionStatus.success).length, equals(1));

      // Replay the exact same purchase callback
      fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      // Must remain active
      expect(entitlementManager.isPremiumActive, isTrue);
      // Must NOT emit a second success celebration event
      expect(stateUpdates.where((s) => s.status == PurchaseActionStatus.success).length, equals(1));

      await sub.cancel();
    });

    test('7. Two distinct legitimate transactions for the same product → not incorrectly deduplicated solely by product ID', () async {
      final stateUpdates = <PurchaseStateUpdate>[];
      final sub = provider.stateStream.listen(stateUpdates.add);

      final purchaseA = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: 'order_A_007',
      );

      fakeIap.emitPurchases([purchaseA]);
      await pumpEventQueue();
      expect(entitlementManager.currentEntitlement.transactionReference, equals('order_A_007'));

      // A distinct legitimate transaction for the same product arrives later
      final purchaseB = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: 'order_B_007',
      );

      fakeIap.emitPurchases([purchaseB]);
      await pumpEventQueue();

      // Must process transaction B because transaction ID is distinct from A
      expect(entitlementManager.currentEntitlement.transactionReference, equals('order_B_007'));
      expect(fakeIap.completedPurchases, contains(purchaseB));

      await sub.cancel();
    });

    test('8. Pending purchase → no success event and entitlement remains inactive', () async {
      final stateUpdates = <PurchaseStateUpdate>[];
      final sub = provider.stateStream.listen(stateUpdates.add);

      final pendingPurchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.pending,
        purchaseID: 'tx_pending_008',
      );

      fakeIap.emitPurchases([pendingPurchase]);
      await pumpEventQueue();

      expect(entitlementManager.isPremiumActive, isFalse);
      expect(provider.currentState.status, equals(PurchaseActionStatus.pending));
      expect(stateUpdates.any((s) => s.status == PurchaseActionStatus.success), isFalse);

      await sub.cancel();
    });

    test('9. Cancelled purchase → no success event and entitlement remains inactive', () async {
      final stateUpdates = <PurchaseStateUpdate>[];
      final sub = provider.stateStream.listen(stateUpdates.add);

      final canceledPurchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.canceled,
        purchaseID: 'tx_canceled_009',
      );

      fakeIap.emitPurchases([canceledPurchase]);
      await pumpEventQueue();

      expect(entitlementManager.isPremiumActive, isFalse);
      expect(provider.currentState.status, equals(PurchaseActionStatus.cancelled));
      expect(stateUpdates.any((s) => s.status == PurchaseActionStatus.success), isFalse);

      await sub.cancel();
    });

    test('10. Billing error → no success event and entitlement remains inactive', () async {
      final stateUpdates = <PurchaseStateUpdate>[];
      final sub = provider.stateStream.listen(stateUpdates.add);

      final errorPurchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.error,
        purchaseID: 'tx_error_010',
        error: IAPError(source: 'google_play', code: 'billing_unavailable', message: 'Network error'),
      );

      fakeIap.emitPurchases([errorPurchase]);
      await pumpEventQueue();

      expect(entitlementManager.isPremiumActive, isFalse);
      expect(provider.currentState.status, equals(PurchaseActionStatus.error));
      expect(stateUpdates.any((s) => s.status == PurchaseActionStatus.success), isFalse);

      await sub.cancel();
    });

    test('11. Restore of an existing entitlement → correct Premium state without duplicate celebration', () async {
      // Pre-activate entitlement
      await entitlementManager.updateEntitlement(
        PremiumEntitlement.active(
          productId: premiumLifetimeProductId,
          transactionReference: 'existing_tx_011',
        ),
      );
      expect(entitlementManager.isPremiumActive, isTrue);

      final stateUpdates = <PurchaseStateUpdate>[];
      final sub = provider.stateStream.listen(stateUpdates.add);

      // Now restore occurs for existing active entitlement
      final restoredPurchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.restored,
        purchaseID: 'existing_tx_011',
      );

      fakeIap.emitPurchases([restoredPurchase]);
      await pumpEventQueue();

      // Entitlement remains active
      expect(entitlementManager.isPremiumActive, isTrue);
      // Must NOT emit a new purchase celebration success event
      expect(stateUpdates.any((s) => s.status == PurchaseActionStatus.success), isFalse);
      expect(provider.currentState.status, isNot(equals(PurchaseActionStatus.success)));

      await sub.cancel();
    });

    test('12. App restart after successful activation → entitlement remains active without replaying a stale success event', () async {
      // Persist active entitlement in secure storage (simulating previous app session)
      final existingEntitlement = PremiumEntitlement.active(
        productId: premiumLifetimeProductId,
        transactionReference: 'active_session_012',
      );
      await storage.write(
        key: PremiumEntitlementManager.keyCachedEntitlement,
        value: jsonEncode(existingEntitlement.toJson()),
      );
      await storage.write(
        key: InAppPurchaseProvider.keyProcessedTransactions,
        value: jsonEncode(['active_session_012']),
      );

      // Restart: Instantiate brand new manager and provider
      final restartedManager = PremiumEntitlementManager(secureStorage: storage);
      await restartedManager.initialize();
      expect(restartedManager.isPremiumActive, isTrue);

      final restartedProvider = InAppPurchaseProvider(
        inAppPurchase: fakeIap,
        entitlementManager: restartedManager,
        secureStorage: storage,
      );

      final stateUpdates = <PurchaseStateUpdate>[];
      final sub = restartedProvider.stateStream.listen(stateUpdates.add);

      await restartedProvider.initialize();

      // Initial state must be idle (transient UI event not replayed)
      expect(restartedProvider.currentState.status, equals(PurchaseActionStatus.idle));
      expect(stateUpdates.any((s) => s.status == PurchaseActionStatus.success), isFalse);

      // If store replays purchase on startup, deduplication suppresses success
      fakeIap.emitPurchases([
        testPurchase(
          productID: premiumLifetimeProductId,
          status: PurchaseStatus.purchased,
          purchaseID: 'active_session_012',
        ),
      ]);
      await pumpEventQueue();

      expect(restartedManager.isPremiumActive, isTrue);
      expect(stateUpdates.any((s) => s.status == PurchaseActionStatus.success), isFalse);

      restartedProvider.dispose();
      restartedManager.dispose();
      await sub.cancel();
    });

    test('13. Transaction completion/acknowledgement failure → safe, retryable handling consistent with plugin', () async {
      fakeIap.completePurchaseThrows = true;

      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: 'tx_ack_fail_013',
      );

      // Must not throw an unhandled exception
      fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      // Entitlement is safely active locally despite store acknowledgement failure
      expect(entitlementManager.isPremiumActive, isTrue);
      expect(provider.currentState.status, equals(PurchaseActionStatus.success));

      // Reset failure for retry
      fakeIap.completePurchaseThrows = false;

      // Re-delivery of uncompleted transaction should acknowledge cleanly
      fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(fakeIap.completedPurchases, contains(purchase));
    });

    test('14. Existing Premium feature-gating behavior → unchanged and correct', () async {
      final freeAccess = DefaultFeatureAccess(entitlementManager);
      expect(freeAccess.canAccess(PremiumFeature.darkMode), isFalse);
      expect(freeAccess.canAccess(PremiumFeature.folderCustomization), isFalse);
      expect(freeAccess.canAccess(PremiumFeature.widgets), isFalse);

      // Purchase unlock
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: 'tx_gating_014',
      );
      fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      // Gating reflects active state immediately
      final premiumAccess = DefaultFeatureAccess(entitlementManager);
      expect(premiumAccess.canAccess(PremiumFeature.darkMode), isTrue);
      expect(premiumAccess.canAccess(PremiumFeature.folderCustomization), isTrue);
      expect(premiumAccess.canAccess(PremiumFeature.widgets), isTrue);
    });

    test('15. Store completion succeeds but durable transaction history persistence fails → entitlement remains active and success is emitted', () async {
      final stateUpdates = <PurchaseStateUpdate>[];
      final sub = provider.stateStream.listen(stateUpdates.add);

      // Fail writing the transaction history key
      storage.failKeys.add(InAppPurchaseProvider.keyProcessedTransactions);

      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: 'tx_history_fail_015',
      );

      fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      // Entitlement must be active
      expect(entitlementManager.isPremiumActive, isTrue);
      // Store completion must have succeeded
      expect(fakeIap.completedPurchases, contains(purchase));
      // Success must be emitted to the user
      expect(provider.currentState.status, equals(PurchaseActionStatus.success));

      await sub.cancel();
    });

    test('16. Unidentified transaction fallback produces stable identity and avoids duplicate processing', () async {
      final stateUpdates = <PurchaseStateUpdate>[];
      final sub = provider.stateStream.listen(stateUpdates.add);

      // Create purchase with missing ID, date, and verification tokens
      final missingIdPurchase = PurchaseDetails(
        purchaseID: '',
        productID: premiumLifetimeProductId,
        verificationData: PurchaseVerificationData(
          localVerificationData: '',
          serverVerificationData: '',
          source: 'test',
        ),
        transactionDate: '',
        status: PurchaseStatus.purchased,
      );
      missingIdPurchase.pendingCompletePurchase = true;

      fakeIap.emitPurchases([missingIdPurchase]);
      await pumpEventQueue();

      expect(entitlementManager.isPremiumActive, isTrue);
      expect(provider.currentState.status, equals(PurchaseActionStatus.success));
      final assignedTxId = provider.currentState.transactionId;
      expect(assignedTxId, isNotNull);
      expect(assignedTxId!.startsWith('tx_unresolved_'), isTrue);

      // Re-emitting the same PurchaseDetails instance uses the stable cached identity
      fakeIap.emitPurchases([missingIdPurchase]);
      await pumpEventQueue();

      // Exactly 1 success event emitted (deduplicated by stable identity)
      final successEvents = stateUpdates.where((s) => s.status == PurchaseActionStatus.success).toList();
      expect(successEvents.length, equals(1));

      await sub.cancel();
    });
  });

  group('Phase 3A.4: Lease Renewal & Safeguard Regression Tests', () {
    const testIssuerUrl = 'https://staging-renewal.quicknotes.test';
    const testKid = 'v1';
    final testSeed = Uint8List.fromList(List.generate(32, (i) => (i * 7 + 5) & 0xff));
    final testPublicKeys = {
      testKid: base64Encode(Ed25519.publicKeyFromSeed(testSeed)),
    };

    String b64Url(List<int> bytes) =>
        base64Url.encode(bytes).replaceAll('=', '');

    String buildSignedJws({
      required String purchaseToken,
      required DateTime issuedAt,
      required DateTime expiresAt,
      String status = 'ACTIVE',
      bool corruptSignature = false,
    }) {
      final header = {'alg': 'EdDSA', 'typ': 'JWT', 'kid': testKid};
      final payload = {
        'iss': testIssuerUrl,
        'aud': PremiumBackendConfig.expectedAudience,
        'sub': JwsLeaseVerifier.sha256Hex(purchaseToken),
        'entitlement': 'premium',
        'product_id': PremiumBackendConfig.expectedProductId,
        'status': status,
        'iat': issuedAt.millisecondsSinceEpoch ~/ 1000,
        'nbf': issuedAt.millisecondsSinceEpoch ~/ 1000,
        'exp': expiresAt.millisecondsSinceEpoch ~/ 1000,
        'jti': 'jti-${issuedAt.millisecondsSinceEpoch}',
      };
      final signingInput = '${b64Url(utf8.encode(jsonEncode(header)))}.${b64Url(utf8.encode(jsonEncode(payload)))}';
      final sig = Ed25519.sign(
        seed: testSeed,
        message: Uint8List.fromList(ascii.encode(signingInput)),
      );
      if (corruptSignature) {
        sig[0] ^= 0xff;
      }
      return '$signingInput.${b64Url(sig)}';
    }

    JwsLease buildLeaseObj({
      required String purchaseToken,
      required DateTime issuedAt,
      required DateTime expiresAt,
    }) {
      return JwsLease(
        kid: testKid,
        issuer: testIssuerUrl,
        audience: PremiumBackendConfig.expectedAudience,
        subject: JwsLeaseVerifier.sha256Hex(purchaseToken),
        entitlement: 'premium',
        productId: PremiumBackendConfig.expectedProductId,
        status: 'ACTIVE',
        issuedAt: issuedAt,
        notBefore: issuedAt,
        expiresAt: expiresAt,
        jti: 'jti-stored',
        rawCompactToken: buildSignedJws(
          purchaseToken: purchaseToken,
          issuedAt: issuedAt,
          expiresAt: expiresAt,
        ),
      );
    }

    Future<({
      Bug002FakeInAppPurchase fakeIap,
      ControllableSecureStorage storage,
      _ControllableHttpTransport transport,
      PremiumEntitlementManager manager,
      InAppPurchaseProvider provider,
    })> createStack({
      bool isDebug = false,
      bool requireLease = true,
      Map<String, String>? initialStorage,
    }) async {
      SharedPreferences.setMockInitialValues({});
      final fakeIap = Bug002FakeInAppPurchase();
      final storage = ControllableSecureStorage(initialStorage);
      final transport = _ControllableHttpTransport();
      final manager = PremiumEntitlementManager(
        secureStorage: storage,
        isDebug: isDebug,
        requireLease: requireLease,
      );
      await manager.initialize();

      final verifier = RemotePurchaseVerifier(
        entitlementManager: manager,
        transport: transport,
        leaseVerifier: JwsLeaseVerifier(testPublicKeys),
        issuerUrl: testIssuerUrl,
        allowUnconfiguredFallback: false,
        isReleaseMode: !isDebug,
      );

      final provider = InAppPurchaseProvider(
        inAppPurchase: fakeIap,
        verifier: verifier,
        entitlementManager: manager,
        secureStorage: storage,
        restoreTimeoutDuration: const Duration(milliseconds: 50),
      );
      await provider.initialize();

      return (
        fakeIap: fakeIap,
        storage: storage,
        transport: transport,
        manager: manager,
        provider: provider,
      );
    }

    test('A. Processed ID + valid lease -> restored duplicate does not reverify', () async {
      final now = DateTime.now().toUtc();
      const txId = 'tx_valid_001';
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.restored,
        purchaseID: txId,
        pendingCompletePurchase: false,
      );

      final stack = await createStack(initialStorage: {
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          PremiumEntitlement.active(
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.google,
            transactionReference: txId,
          ).toJson(),
        ),
        PremiumEntitlementManager.keyCachedLease: jsonEncode(
          buildLeaseObj(
            purchaseToken: 'server_$txId',
            issuedAt: now.subtract(const Duration(hours: 2)),
            expiresAt: now.add(const Duration(days: 6)),
          ).toJson(),
        ),
        InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txId]),
      });
      addTearDown(() {
        stack.provider.dispose();
        stack.manager.dispose();
      });

      final states = <PurchaseStateUpdate>[];
      final sub = stack.provider.stateStream.listen(states.add);

      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(0));
      expect(stack.manager.isPremiumActive, isTrue);
      expect(states.any((s) => s.status == PurchaseActionStatus.success), isFalse);
      await sub.cancel();
    });

    test('B. Processed ID + expired lease -> restored transaction renews via remote verifier without success dialog', () async {
      final now = DateTime.now().toUtc();
      const txId = 'tx_expired_002';
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.restored,
        purchaseID: txId,
        pendingCompletePurchase: false,
      );

      final stack = await createStack(initialStorage: {
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          PremiumEntitlement.active(
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.google,
            transactionReference: txId,
          ).toJson(),
        ),
        PremiumEntitlementManager.keyCachedLease: jsonEncode(
          buildLeaseObj(
            purchaseToken: 'server_$txId',
            issuedAt: now.subtract(const Duration(days: 8)),
            expiresAt: now.subtract(const Duration(days: 1)),
          ).toJson(),
        ),
        InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txId]),
      });
      addTearDown(() {
        stack.provider.dispose();
        stack.manager.dispose();
      });

      expect(stack.manager.isLeaseExpired, isTrue);
      expect(stack.manager.isPremiumActive, isFalse);

      stack.transport.statusCode = 200;
      stack.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txId',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      });

      final states = <PurchaseStateUpdate>[];
      final sub = stack.provider.stateStream.listen(states.add);

      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(1));
      expect(stack.manager.isPremiumActive, isTrue);
      expect(stack.manager.isLeaseExpired, isFalse);
      expect(stack.provider.currentState.status, equals(PurchaseActionStatus.idle));
      expect(states.any((s) => s.status == PurchaseActionStatus.success), isFalse);
      expect(stack.fakeIap.completedPurchases, isEmpty);
      expect(
        jsonDecode(stack.storage._data[InAppPurchaseProvider.keyProcessedTransactions]!),
        equals([txId]),
      );
      await sub.cancel();
    });

    test('C. Processed ID + requiresReverification -> restored transaction renews cleanly', () async {
      final now = DateTime.now().toUtc();
      const txId = 'tx_reverify_003';
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.restored,
        purchaseID: txId,
        pendingCompletePurchase: false,
      );

      final stack = await createStack(initialStorage: {
        // Active cached entitlement without cached JWS lease triggers requiresReverification = true
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          PremiumEntitlement.active(
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.google,
            transactionReference: txId,
          ).toJson(),
        ),
        InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txId]),
      });
      addTearDown(() {
        stack.provider.dispose();
        stack.manager.dispose();
      });

      expect(stack.manager.requiresReverification, isTrue);
      expect(stack.manager.isPremiumActive, isFalse);

      stack.transport.statusCode = 200;
      stack.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txId',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      });

      final states = <PurchaseStateUpdate>[];
      final sub = stack.provider.stateStream.listen(states.add);

      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(1));
      expect(stack.manager.requiresReverification, isFalse);
      expect(stack.manager.isPremiumActive, isTrue);
      expect(states.any((s) => s.status == PurchaseActionStatus.success), isFalse);
      expect(stack.provider.currentState.status, equals(PurchaseActionStatus.idle));
      await sub.cancel();
    });

    test('D. Processed ID + expired lease -> manual restorePurchases() triggers renewal', () async {
      final now = DateTime.now().toUtc();
      const txId = 'tx_manual_restore_004';
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.restored,
        purchaseID: txId,
        pendingCompletePurchase: false,
      );

      final stack = await createStack(initialStorage: {
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          PremiumEntitlement.active(
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.google,
            transactionReference: txId,
          ).toJson(),
        ),
        PremiumEntitlementManager.keyCachedLease: jsonEncode(
          buildLeaseObj(
            purchaseToken: 'server_$txId',
            issuedAt: now.subtract(const Duration(days: 9)),
            expiresAt: now.subtract(const Duration(days: 2)),
          ).toJson(),
        ),
        InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txId]),
      });
      addTearDown(() {
        stack.provider.dispose();
        stack.manager.dispose();
      });

      stack.transport.statusCode = 200;
      stack.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txId',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      });

      final states = <PurchaseStateUpdate>[];
      final sub = stack.provider.stateStream.listen(states.add);

      final initiated = await stack.provider.restorePurchases();
      expect(initiated, isTrue);
      expect(stack.fakeIap.restorePurchasesCalled, isTrue);

      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(1));
      expect(stack.manager.isPremiumActive, isTrue);
      expect(states.any((s) => s.status == PurchaseActionStatus.success), isFalse);
      expect(stack.provider.currentState.status, equals(PurchaseActionStatus.idle));
      await sub.cancel();
    });

    test('E1 & E2. Expired lease renewal fails closed on HTTP 500 or invalid JWS signature and allows retry', () async {
      final now = DateTime.now().toUtc();
      const txId = 'tx_verify_fail_005';
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.restored,
        purchaseID: txId,
        pendingCompletePurchase: true,
      );

      final stack = await createStack(initialStorage: {
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          PremiumEntitlement.active(
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.google,
            transactionReference: txId,
          ).toJson(),
        ),
        PremiumEntitlementManager.keyCachedLease: jsonEncode(
          buildLeaseObj(
            purchaseToken: 'server_$txId',
            issuedAt: now.subtract(const Duration(days: 8)),
            expiresAt: now.subtract(const Duration(days: 1)),
          ).toJson(),
        ),
        InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txId]),
      });
      addTearDown(() {
        stack.provider.dispose();
        stack.manager.dispose();
      });

      // E1: HTTP 500
      stack.transport.statusCode = 500;
      stack.transport.responseBody = jsonEncode({'error': 'internal'});
      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(1));
      expect(stack.manager.isPremiumActive, isFalse);
      expect(stack.provider.currentState.status, equals(PurchaseActionStatus.error));
      expect(stack.fakeIap.completedPurchases, isEmpty);

      // E2: HTTP 200 with tampered JWS signature
      stack.transport.statusCode = 200;
      stack.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txId',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
          corruptSignature: true,
        ),
      });
      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(2));
      expect(stack.manager.isPremiumActive, isFalse);
      expect(stack.provider.currentState.status, equals(PurchaseActionStatus.error));
      expect(stack.fakeIap.completedPurchases, isEmpty);

      // Subsequent valid verification succeeds
      stack.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txId',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      });
      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(3));
      expect(stack.manager.isPremiumActive, isTrue);
      expect(stack.fakeIap.completedPurchases, contains(purchase));
    });

    test('E3. Revoked safeguard: HTTP 403 revokes entitlement and subsequent replays do NOT repeatedly verify', () async {
      final now = DateTime.now().toUtc();
      const txId = 'tx_revoked_006';
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.restored,
        purchaseID: txId,
        pendingCompletePurchase: true,
      );

      final stack = await createStack(initialStorage: {
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          PremiumEntitlement.active(
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.google,
            transactionReference: txId,
          ).toJson(),
        ),
        PremiumEntitlementManager.keyCachedLease: jsonEncode(
          buildLeaseObj(
            purchaseToken: 'server_$txId',
            issuedAt: now.subtract(const Duration(days: 8)),
            expiresAt: now.subtract(const Duration(days: 1)),
          ).toJson(),
        ),
        InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txId]),
      });
      addTearDown(() {
        stack.provider.dispose();
        stack.manager.dispose();
      });

      stack.transport.statusCode = 403;
      stack.transport.responseBody = jsonEncode({
        'status': 'REVOKED',
        'reason': 'GOOGLE_PLAY_CANCELLED',
      });

      // Expired lease reaches verifier once, which confirms authoritative revocation
      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(1));
      expect(stack.manager.isPremiumActive, isFalse);
      expect(stack.manager.status, equals(EntitlementStatus.revoked));
      expect(stack.manager.currentLease, isNull);

      // Re-emitting the known revoked txId must NOT keep hammering /verify-purchase
      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();
      expect(stack.transport.postCount, equals(1));
      expect(stack.manager.status, equals(EntitlementStatus.revoked));

      // Across app restart with cached revoked entitlement + processed txId, automatic restore replay also skips verification
      final restartedManager = PremiumEntitlementManager(
        secureStorage: stack.storage,
        isDebug: false,
        requireLease: true,
      );
      await restartedManager.initialize();
      expect(restartedManager.authoritativeEntitlement.status, equals(EntitlementStatus.revoked));

      final restartedVerifier = RemotePurchaseVerifier(
        entitlementManager: restartedManager,
        transport: stack.transport,
        leaseVerifier: JwsLeaseVerifier(testPublicKeys),
        issuerUrl: testIssuerUrl,
        allowUnconfiguredFallback: false,
        isReleaseMode: true,
      );
      final restartedProvider = InAppPurchaseProvider(
        inAppPurchase: stack.fakeIap,
        verifier: restartedVerifier,
        entitlementManager: restartedManager,
        secureStorage: stack.storage,
        restoreTimeoutDuration: const Duration(milliseconds: 50),
      );
      await restartedProvider.initialize();
      addTearDown(() {
        restartedProvider.dispose();
        restartedManager.dispose();
      });

      restartedProvider.onAppResume();
      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(1));
      expect(restartedManager.isPremiumActive, isFalse);
      expect(restartedManager.authoritativeEntitlement.status, equals(EntitlementStatus.revoked));
    });

    test('F. Offline failure during expired lease renewal fails closed and succeeds once back online', () async {
      final now = DateTime.now().toUtc();
      const txId = 'tx_offline_007';
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.restored,
        purchaseID: txId,
        pendingCompletePurchase: false,
      );

      final stack = await createStack(initialStorage: {
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          PremiumEntitlement.active(
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.google,
            transactionReference: txId,
          ).toJson(),
        ),
        PremiumEntitlementManager.keyCachedLease: jsonEncode(
          buildLeaseObj(
            purchaseToken: 'server_$txId',
            issuedAt: now.subtract(const Duration(days: 8)),
            expiresAt: now.subtract(const Duration(days: 1)),
          ).toJson(),
        ),
        InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txId]),
      });
      addTearDown(() {
        stack.provider.dispose();
        stack.manager.dispose();
      });

      stack.transport.shouldThrow = true;
      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(1));
      expect(stack.manager.isPremiumActive, isFalse);
      expect(stack.manager.isLeaseExpired, isTrue);
      expect(stack.provider.currentState.status, equals(PurchaseActionStatus.error));

      // Device back online
      stack.transport.shouldThrow = false;
      stack.transport.statusCode = 200;
      stack.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txId',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      });

      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(2));
      expect(stack.manager.isPremiumActive, isTrue);
      expect(stack.manager.isLeaseExpired, isFalse);
    });

    test('H & I. New purchase flow and valid-lease duplicate PurchaseStatus.purchased protection remain intact', () async {
      final now = DateTime.now().toUtc();
      const txId = 'tx_new_008';
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: txId,
        pendingCompletePurchase: true,
      );

      final stack = await createStack();
      addTearDown(() {
        stack.provider.dispose();
        stack.manager.dispose();
      });

      stack.transport.statusCode = 200;
      stack.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txId',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      });

      final states = <PurchaseStateUpdate>[];
      final sub = stack.provider.stateStream.listen(states.add);

      // Test H: New purchase emits success once and persists txId
      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(1));
      expect(stack.manager.isPremiumActive, isTrue);
      expect(stack.fakeIap.completedPurchases.length, equals(1));
      expect(states.where((s) => s.status == PurchaseActionStatus.success).length, equals(1));

      // Test I: Duplicate PurchaseStatus.purchased with valid lease skips verification and emits no duplicate success
      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(1));
      expect(stack.fakeIap.completedPurchases.length, equals(2));
      expect(states.where((s) => s.status == PurchaseActionStatus.success).length, equals(1));
      await sub.cancel();
    });

    test('Lease persistence failure aborts activation and completePurchase(), allowing clean retry', () async {
      final now = DateTime.now().toUtc();
      const txId = 'tx_persist_fail_009';
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.restored,
        purchaseID: txId,
        pendingCompletePurchase: true,
      );

      final stack = await createStack(initialStorage: {
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          PremiumEntitlement.active(
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.google,
            transactionReference: txId,
          ).toJson(),
        ),
        PremiumEntitlementManager.keyCachedLease: jsonEncode(
          buildLeaseObj(
            purchaseToken: 'server_$txId',
            issuedAt: now.subtract(const Duration(days: 8)),
            expiresAt: now.subtract(const Duration(days: 1)),
          ).toJson(),
        ),
        InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txId]),
      });
      addTearDown(() {
        stack.provider.dispose();
        stack.manager.dispose();
      });

      stack.storage.failKeys.add(PremiumEntitlementManager.keyCachedLease);
      stack.transport.statusCode = 200;
      stack.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txId',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      });

      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      // Update rolled back to expired lease -> provider rejects activation & skips completePurchase()
      expect(stack.transport.postCount, equals(1));
      expect(stack.manager.isPremiumActive, isFalse);
      expect(stack.manager.isLeaseExpired, isTrue);
      expect(stack.provider.currentState.status, equals(PurchaseActionStatus.error));
      expect(stack.fakeIap.completedPurchases, isEmpty);

      // Clear storage fault -> retry succeeds cleanly
      stack.storage.failKeys.remove(PremiumEntitlementManager.keyCachedLease);
      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(2));
      expect(stack.manager.isPremiumActive, isTrue);
      expect(stack.manager.isLeaseExpired, isFalse);
      expect(stack.fakeIap.completedPurchases, contains(purchase));
    });

    test('PurchaseStatus.purchased parity on expired lease & debug PremiumTestMode.free isolation', () async {
      final now = DateTime.now().toUtc();
      const txExpired = 'tx_purchased_expired_010';
      const txValid = 'tx_debug_free_011';

      // Part 1: PurchaseStatus.purchased with expired lease renews silently without duplicate celebration
      final stackExpired = await createStack(initialStorage: {
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          PremiumEntitlement.active(
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.google,
            transactionReference: txExpired,
          ).toJson(),
        ),
        PremiumEntitlementManager.keyCachedLease: jsonEncode(
          buildLeaseObj(
            purchaseToken: 'server_$txExpired',
            issuedAt: now.subtract(const Duration(days: 8)),
            expiresAt: now.subtract(const Duration(days: 1)),
          ).toJson(),
        ),
        InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txExpired]),
      });
      addTearDown(() {
        stackExpired.provider.dispose();
        stackExpired.manager.dispose();
      });

      stackExpired.transport.statusCode = 200;
      stackExpired.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txExpired',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      });

      final expiredStates = <PurchaseStateUpdate>[];
      final sub1 = stackExpired.provider.stateStream.listen(expiredStates.add);
      stackExpired.fakeIap.emitPurchases([
        testPurchase(
          productID: premiumLifetimeProductId,
          status: PurchaseStatus.purchased,
          purchaseID: txExpired,
          pendingCompletePurchase: true,
        ),
      ]);
      await pumpEventQueue();

      expect(stackExpired.transport.postCount, equals(1));
      expect(stackExpired.manager.isPremiumActive, isTrue);
      expect(stackExpired.fakeIap.completedPurchases.length, equals(1));
      expect(expiredStates.any((s) => s.status == PurchaseActionStatus.success), isFalse);
      await sub1.cancel();

      // Part 2: Debug PremiumTestMode.free forces isPremiumActive=false while authoritative lease is valid -> deduplicates
      final stackDebug = await createStack(
        isDebug: true,
        requireLease: true,
        initialStorage: {
          PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
            PremiumEntitlement.active(
              productId: premiumLifetimeProductId,
              storeSource: StoreSource.google,
              transactionReference: txValid,
            ).toJson(),
          ),
          PremiumEntitlementManager.keyCachedLease: jsonEncode(
            buildLeaseObj(
              purchaseToken: 'server_$txValid',
              issuedAt: now.subtract(const Duration(hours: 1)),
              expiresAt: now.add(const Duration(days: 6)),
            ).toJson(),
          ),
          InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txValid]),
        },
      );
      addTearDown(() {
        stackDebug.provider.dispose();
        stackDebug.manager.dispose();
      });

      await stackDebug.manager.setDebugTestMode(PremiumTestMode.free);
      expect(stackDebug.manager.isPremiumActive, isFalse);

      stackDebug.fakeIap.emitPurchases([
        testPurchase(
          productID: premiumLifetimeProductId,
          status: PurchaseStatus.restored,
          purchaseID: txValid,
          pendingCompletePurchase: false,
        ),
      ]);
      await pumpEventQueue();

      expect(stackDebug.transport.postCount, equals(0));
    });

    test('Phase 3A.4.1 Test A & B — Missing lease + requiresReverification + lease write failure fails closed, then recovers on retry', () async {
      final now = DateTime.now().toUtc();
      const txId = 'tx_3a41_missing_lease_001';
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.restored,
        purchaseID: txId,
        pendingCompletePurchase: true,
      );

      // Variant 1: Active cached entitlement (without transactionReference or lease) -> requiresReverification = true.
      // keyProcessedTransactions is empty so we verify failure never marks txId as processed.
      final stack = await createStack(initialStorage: {
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          PremiumEntitlement.active(
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.unknown,
          ).toJson(),
        ),
      });
      addTearDown(() {
        stack.provider.dispose();
        stack.manager.dispose();
      });

      expect(stack.manager.currentLease, isNull);
      expect(stack.manager.requiresReverification, isTrue);
      expect(stack.manager.isPremiumActive, isFalse);

      // Force keyCachedLease write failure while remote verification + JWS succeed
      stack.storage.failKeys.add(PremiumEntitlementManager.keyCachedLease);
      stack.transport.statusCode = 200;
      stack.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txId',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      });

      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      // Test A assertions: must fail closed completely
      expect(stack.transport.postCount, equals(1));
      expect(stack.manager.isPremiumActive, isFalse);
      expect(stack.manager.requiresReverification, isTrue);
      expect(stack.manager.currentLease, isNull);
      expect(stack.storage._data[PremiumEntitlementManager.keyCachedLease], isNull);
      expect(stack.storage._data[InAppPurchaseProvider.keyProcessedTransactions], isNull);
      expect(stack.fakeIap.completedPurchases, isEmpty);
      expect(stack.provider.currentState.status, equals(PurchaseActionStatus.error));

      // Test B: Restore secure-storage writes and reconcile/re-emit the same transaction
      stack.storage.failKeys.remove(PremiumEntitlementManager.keyCachedLease);
      await stack.provider.reconcilePurchases(isUserTriggered: true);
      expect(stack.fakeIap.restorePurchasesCalled, isTrue);

      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      // Test B assertions: retry runs remote verification again, persists lease, activates, completes once
      expect(stack.transport.postCount, equals(2));
      expect(stack.manager.currentLease, isNotNull);
      expect(stack.storage._data[PremiumEntitlementManager.keyCachedLease], isNotNull);
      expect(stack.manager.requiresReverification, isFalse);
      expect(stack.manager.isPremiumActive, isTrue);
      expect(stack.fakeIap.completedPurchases, equals([purchase]));
      expect(
        jsonDecode(stack.storage._data[InAppPurchaseProvider.keyProcessedTransactions]!),
        equals([txId]),
      );

      // Variant 2: Pre-processed txId + missing lease + requiresReverification + write failure also stays retryable
      const txId2 = 'tx_3a41_missing_lease_preproc_002';
      final purchase2 = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.restored,
        purchaseID: txId2,
        pendingCompletePurchase: true,
      );
      final stackPre = await createStack(initialStorage: {
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          PremiumEntitlement.active(
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.google,
            transactionReference: txId2,
          ).toJson(),
        ),
        InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txId2]),
      });
      addTearDown(() {
        stackPre.provider.dispose();
        stackPre.manager.dispose();
      });

      stackPre.storage.failKeys.add(PremiumEntitlementManager.keyCachedLease);
      stackPre.transport.statusCode = 200;
      stackPre.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txId2',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      });

      stackPre.fakeIap.emitPurchases([purchase2]);
      await pumpEventQueue();

      expect(stackPre.transport.postCount, equals(1));
      expect(stackPre.manager.isPremiumActive, isFalse);
      expect(stackPre.manager.requiresReverification, isTrue);
      expect(stackPre.fakeIap.completedPurchases, isEmpty);

      stackPre.storage.failKeys.remove(PremiumEntitlementManager.keyCachedLease);
      stackPre.fakeIap.emitPurchases([purchase2]);
      await pumpEventQueue();

      expect(stackPre.transport.postCount, equals(2));
      expect(stackPre.manager.isPremiumActive, isTrue);
      expect(stackPre.manager.requiresReverification, isFalse);
      expect(stackPre.fakeIap.completedPurchases, equals([purchase2]));
    });

    test('Phase 3A.4.1 Test C — Existing expired lease rollback preserves expired state and allows retry', () async {
      final rawNow = DateTime.now().toUtc();
      final now = DateTime.fromMillisecondsSinceEpoch(
        (rawNow.millisecondsSinceEpoch ~/ 1000) * 1000,
        isUtc: true,
      );
      const txId = 'tx_3a41_expired_rollback_002';
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.restored,
        purchaseID: txId,
        pendingCompletePurchase: true,
      );
      final oldExpiredLease = buildLeaseObj(
        purchaseToken: 'server_$txId',
        issuedAt: now.subtract(const Duration(days: 8)),
        expiresAt: now.subtract(const Duration(days: 1)),
      );

      final stack = await createStack(initialStorage: {
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          PremiumEntitlement.active(
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.google,
            transactionReference: txId,
          ).toJson(),
        ),
        PremiumEntitlementManager.keyCachedLease: jsonEncode(oldExpiredLease.toJson()),
        InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txId]),
      });
      addTearDown(() {
        stack.provider.dispose();
        stack.manager.dispose();
      });

      stack.storage.failKeys.add(PremiumEntitlementManager.keyCachedLease);
      stack.transport.statusCode = 200;
      stack.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txId',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      });

      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      // Rolled back to previous expired lease; inactive and incomplete
      expect(stack.transport.postCount, equals(1));
      expect(stack.manager.currentLease, equals(oldExpiredLease));
      expect(stack.manager.isLeaseExpired, isTrue);
      expect(stack.manager.isPremiumActive, isFalse);
      expect(stack.fakeIap.completedPurchases, isEmpty);

      // Recovers cleanly when storage succeeds
      stack.storage.failKeys.remove(PremiumEntitlementManager.keyCachedLease);
      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(2));
      expect(stack.manager.isPremiumActive, isTrue);
      expect(stack.manager.isLeaseExpired, isFalse);
      expect(stack.fakeIap.completedPurchases, equals([purchase]));
    });

    test('Phase 3A.4.1 Test D — Successful persistence writes lease, activates, and records tx history afterward', () async {
      final now = DateTime.now().toUtc();
      const txId = 'tx_3a41_clean_persist_003';
      final purchase = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: txId,
        pendingCompletePurchase: true,
      );

      final stack = await createStack();
      addTearDown(() {
        stack.provider.dispose();
        stack.manager.dispose();
      });

      expect(stack.storage._data[InAppPurchaseProvider.keyProcessedTransactions], isNull);
      expect(stack.storage._data[PremiumEntitlementManager.keyCachedLease], isNull);

      stack.transport.statusCode = 200;
      stack.transport.responseBody = jsonEncode({
        'status': 'ACTIVE',
        'lease_token': buildSignedJws(
          purchaseToken: 'server_$txId',
          issuedAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      });

      stack.fakeIap.emitPurchases([purchase]);
      await pumpEventQueue();

      expect(stack.transport.postCount, equals(1));
      expect(stack.manager.isPremiumActive, isTrue);
      expect(stack.manager.currentLease, isNotNull);
      expect(stack.storage._data[PremiumEntitlementManager.keyCachedLease], isNotNull);
      expect(stack.storage._data[PremiumEntitlementManager.keyCachedEntitlement], isNotNull);
      expect(
        jsonDecode(stack.storage._data[InAppPurchaseProvider.keyProcessedTransactions]!),
        equals([txId]),
      );
      expect(stack.fakeIap.completedPurchases, equals([purchase]));
    });

    test('Phase 3A.4.1 Test E — Valid tx deduplicated, revoked blocked, and concurrent duplicates verify once', () async {
      final now = DateTime.now().toUtc();

      // 1. Concurrent duplicate events during verification call verifier once
      const txConcurrent = 'tx_3a41_concurrent_004';
      SharedPreferences.setMockInitialValues({});
      final fakeIap1 = Bug002FakeInAppPurchase();
      final storage1 = ControllableSecureStorage();
      final delayedTransport = _DelayedHttpTransport(
        responseBody: jsonEncode({
          'status': 'ACTIVE',
          'lease_token': buildSignedJws(
            purchaseToken: 'server_$txConcurrent',
            issuedAt: now,
            expiresAt: now.add(const Duration(days: 7)),
          ),
        }),
      );
      final manager1 = PremiumEntitlementManager(
        secureStorage: storage1,
        isDebug: false,
        requireLease: true,
      );
      await manager1.initialize();
      final verifier1 = RemotePurchaseVerifier(
        entitlementManager: manager1,
        transport: delayedTransport,
        leaseVerifier: JwsLeaseVerifier(testPublicKeys),
        issuerUrl: testIssuerUrl,
        allowUnconfiguredFallback: false,
        isReleaseMode: true,
      );
      final provider1 = InAppPurchaseProvider(
        inAppPurchase: fakeIap1,
        verifier: verifier1,
        entitlementManager: manager1,
        secureStorage: storage1,
        restoreTimeoutDuration: const Duration(milliseconds: 50),
      );
      await provider1.initialize();
      addTearDown(() {
        provider1.dispose();
        manager1.dispose();
      });

      final pConcurrent = testPurchase(
        productID: premiumLifetimeProductId,
        status: PurchaseStatus.purchased,
        purchaseID: txConcurrent,
        pendingCompletePurchase: true,
      );
      fakeIap1.emitPurchases([pConcurrent]);
      fakeIap1.emitPurchases([pConcurrent]);
      await pumpEventQueue();
      expect(delayedTransport.postCount, equals(1));

      delayedTransport.completer.complete(
        HttpResponseData(statusCode: 200, body: delayedTransport.responseBody),
      );
      await pumpEventQueue();
      expect(manager1.isPremiumActive, isTrue);

      // Re-emit valid processed tx -> stays deduplicated
      fakeIap1.emitPurchases([pConcurrent]);
      await pumpEventQueue();
      expect(delayedTransport.postCount, equals(1));

      // 2. Revoked processed tx stays blocked
      const txRevoked = 'tx_3a41_revoked_005';
      final stackRevoked = await createStack(initialStorage: {
        PremiumEntitlementManager.keyCachedEntitlement: jsonEncode(
          const PremiumEntitlement(
            status: EntitlementStatus.revoked,
            productId: premiumLifetimeProductId,
            storeSource: StoreSource.google,
            transactionReference: txRevoked,
          ).toJson(),
        ),
        InAppPurchaseProvider.keyProcessedTransactions: jsonEncode([txRevoked]),
      });
      addTearDown(() {
        stackRevoked.provider.dispose();
        stackRevoked.manager.dispose();
      });

      stackRevoked.fakeIap.emitPurchases([
        testPurchase(
          productID: premiumLifetimeProductId,
          status: PurchaseStatus.restored,
          purchaseID: txRevoked,
          pendingCompletePurchase: false,
        ),
      ]);
      await pumpEventQueue();
      expect(stackRevoked.transport.postCount, equals(0));
      expect(stackRevoked.manager.isPremiumActive, isFalse);
    });
  });
}

class _ControllableHttpTransport implements HttpTransport {
  int statusCode = 200;
  String responseBody = '{}';
  bool shouldThrow = false;
  int postCount = 0;

  @override
  Future<HttpResponseData> post({
    required Uri url,
    required Map<String, String> headers,
    required String body,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    postCount++;
    if (shouldThrow) {
      throw Exception('Simulated offline / socket error');
    }
    return HttpResponseData(
      statusCode: statusCode,
      body: responseBody,
    );
  }
}

class _DelayedHttpTransport implements HttpTransport {
  final String responseBody;
  final Completer<HttpResponseData> completer = Completer<HttpResponseData>();
  int postCount = 0;

  _DelayedHttpTransport({required this.responseBody});

  @override
  Future<HttpResponseData> post({
    required Uri url,
    required Map<String, String> headers,
    required String body,
    Duration timeout = const Duration(seconds: 10),
  }) {
    postCount++;
    return completer.future;
  }
}

class _TemporaryFailingPurchaseVerifier implements PurchaseVerifier {
  @override
  Future<PremiumEntitlement?> verifyPurchase(PurchaseDetails purchaseDetails) async {
    // Return null simulating network timeout / temporary server failure
    return null;
  }
}

class _DelayedPurchaseVerifier implements PurchaseVerifier {
  final Completer<PremiumEntitlement?> completer = Completer<PremiumEntitlement?>();
  int callCount = 0;

  @override
  Future<PremiumEntitlement?> verifyPurchase(PurchaseDetails purchaseDetails) async {
    callCount++;
    return completer.future;
  }
}
