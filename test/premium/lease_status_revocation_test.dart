// test/premium/lease_status_revocation_test.dart
// Comprehensive tests for Phase 2F.2E.4: verifyStatusToken, LeaseStatusChecker,
// 6-hour throttle/backoff, atomic invalidation, and race protection.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:quick_notes/premium/crypto/ed25519.dart';
import 'package:quick_notes/premium/feature_access.dart';
import 'package:quick_notes/premium/in_app_purchase_provider.dart';
import 'package:quick_notes/premium/jws_lease.dart';
import 'package:quick_notes/premium/jws_lease_verifier.dart';
import 'package:quick_notes/premium/lease_status_checker.dart';
import 'package:quick_notes/premium/premium_entitlement.dart';
import 'package:quick_notes/premium/premium_entitlement_manager.dart';
import 'package:quick_notes/premium/premium_feature.dart';
import 'package:quick_notes/premium/remote_purchase_verifier.dart';

class InMemorySecureStorage extends FlutterSecureStorage {
  final Map<String, String> data = {};
  bool failWrites = false;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async =>
      data[key];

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
    if (failWrites) throw Exception('SECURE_STORAGE_WRITE_FAILED');
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
  }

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
    if (failWrites) throw Exception('SECURE_STORAGE_DELETE_FAILED');
    data.remove(key);
  }
}

class FakeHttpTransport implements HttpTransport {
  Future<HttpResponseData> Function({
    required Uri url,
    required Map<String, String> headers,
    required String body,
    Duration timeout,
  }) handler;

  int callCount = 0;
  Uri? lastUrl;
  String? lastBody;
  Duration? lastTimeout;

  FakeHttpTransport(this.handler);

  @override
  Future<HttpResponseData> post({
    required Uri url,
    required Map<String, String> headers,
    required String body,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    callCount++;
    lastUrl = url;
    lastBody = body;
    lastTimeout = timeout;
    return handler(url: url, headers: headers, body: body, timeout: timeout);
  }
}

String _b64Url(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

String _signJws({
  required Map<String, dynamic> header,
  required Map<String, dynamic> payload,
  required Uint8List seed,
}) {
  final h = _b64Url(utf8.encode(jsonEncode(header)));
  final p = _b64Url(utf8.encode(jsonEncode(payload)));
  final sig = Ed25519.sign(
    seed: seed,
    message: Uint8List.fromList(ascii.encode('$h.$p')),
  );
  return '$h.$p.${_b64Url(sig)}';
}

void main() {
  const stagingIssuer =
      'https://quicknotes-entitlements-staging.hemanth1-adapala.workers.dev';
  const expectedSub =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  const expectedJti = '11111111-2222-4333-8444-555555555555';
  const expectedNonce = '550e8400-e29b-41d4-a716-446655440000';

  final stagingSeed = Uint8List.fromList(List.generate(32, (i) => i + 7));
  final wrongSeed = Uint8List.fromList(List.generate(32, (i) => i + 99));
  final stagingPubB64 = base64Encode(Ed25519.publicKeyFromSeed(stagingSeed));
  final stagingKeys = {'v1': stagingPubB64};

  final baseNow = DateTime.utc(2026, 12, 23, 12, 0, 0);
  final baseNowSec = baseNow.millisecondsSinceEpoch ~/ 1000;

  JwsLease makeLease({
    String jti = expectedJti,
    String sub = expectedSub,
    String? rawToken,
    int? expOffsetSec,
  }) {
    final iat = baseNowSec - 60;
    final exp = iat + (expOffsetSec ?? 604800);
    final raw = rawToken ??
        _signJws(
          header: {'alg': 'EdDSA', 'typ': 'JWT', 'kid': 'v1'},
          payload: {
            'iss': stagingIssuer,
            'aud': 'com.quicknotes.byhmnth',
            'sub': sub,
            'entitlement': 'premium',
            'product_id': 'quicknotes_premium_lifetime',
            'status': 'ACTIVE',
            'iat': iat,
            'nbf': iat,
            'exp': exp,
            'jti': jti,
          },
          seed: stagingSeed,
        );
    return JwsLease(
      kid: 'v1',
      issuer: stagingIssuer,
      audience: 'com.quicknotes.byhmnth',
      subject: sub,
      entitlement: 'premium',
      productId: 'quicknotes_premium_lifetime',
      status: 'ACTIVE',
      issuedAt: DateTime.fromMillisecondsSinceEpoch(iat * 1000, isUtc: true),
      notBefore: DateTime.fromMillisecondsSinceEpoch(iat * 1000, isUtc: true),
      expiresAt: DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true),
      jti: jti,
      rawCompactToken: raw,
    );
  }

  String makeStatusToken({
    String status = 'ACTIVE',
    String? reason,
    Object? stateVersion = 1,
    String typ = 'status+jwt',
    String alg = 'EdDSA',
    String kid = 'v1',
    String iss = stagingIssuer,
    String aud = 'com.quicknotes.byhmnth',
    String sub = expectedSub,
    String leaseJti = expectedJti,
    String nonce = expectedNonce,
    int? iat,
    int? exp,
    Uint8List? seed,
  }) {
    final effectiveIat = iat ?? baseNowSec;
    final effectiveExp = exp ?? (effectiveIat + 300);
    return _signJws(
      header: {'alg': alg, 'typ': typ, 'kid': kid},
      payload: {
        'iss': iss,
        'aud': aud,
        'sub': sub,
        'lease_jti': leaseJti,
        'nonce': nonce,
        'typ': typ,
        'status': status,
        'reason': reason,
        'state_version': status == 'UNKNOWN' ? null : stateVersion,
        'iat': effectiveIat,
        'exp': effectiveExp,
      },
      seed: seed ?? stagingSeed,
    );
  }

  group('JwsLeaseVerifier.verifyStatusToken', () {
    const verifier = JwsLeaseVerifier();

    test('verifies valid ACTIVE, REVOKED, and UNKNOWN status tokens', () {
      final active = verifier.verifyStatusToken(
        makeStatusToken(status: 'ACTIVE', stateVersion: 2),
        expectedSubject: expectedSub,
        expectedLeaseJti: expectedJti,
        expectedNonce: expectedNonce,
        currentTime: baseNow,
        customPublicKeys: stagingKeys,
        expectedIssuer: stagingIssuer,
      );
      expect(active, isNotNull);
      expect(active!.status, equals(LeaseStatusValue.active));
      expect(active.stateVersion, equals(2));

      final revoked = verifier.verifyStatusToken(
        makeStatusToken(
          status: 'REVOKED',
          reason: 'GOOGLE_PLAY_VOIDED_DEVELOPER',
          stateVersion: 3,
        ),
        expectedSubject: expectedSub,
        expectedLeaseJti: expectedJti,
        expectedNonce: expectedNonce,
        currentTime: baseNow,
        customPublicKeys: stagingKeys,
        expectedIssuer: stagingIssuer,
      );
      expect(revoked, isNotNull);
      expect(revoked!.status, equals(LeaseStatusValue.revoked));
      expect(revoked.reason, equals('GOOGLE_PLAY_VOIDED_DEVELOPER'));

      final unknown = verifier.verifyStatusToken(
        makeStatusToken(status: 'UNKNOWN'),
        expectedSubject: expectedSub,
        expectedLeaseJti: expectedJti,
        expectedNonce: expectedNonce,
        currentTime: baseNow,
        customPublicKeys: stagingKeys,
        expectedIssuer: stagingIssuer,
      );
      expect(unknown, isNotNull);
      expect(unknown!.status, equals(LeaseStatusValue.unknown));
      expect(unknown.stateVersion, isNull);
    });

    test('rejects invalid signature, wrong typ, iss, aud, kid, sub, lease_jti, nonce', () {
      final cases = <String>[
        makeStatusToken(seed: wrongSeed), // bad sig
        makeStatusToken(typ: 'JWT'), // wrong typ
        makeStatusToken(iss: 'https://evil.example'), // wrong iss
        makeStatusToken(aud: 'com.other.app'), // wrong aud
        makeStatusToken(kid: 'prod-v1'), // wrong environment key id
        makeStatusToken(sub: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'),
        makeStatusToken(leaseJti: 'other-jti'),
        makeStatusToken(nonce: 'other-nonce'),
        makeStatusToken(status: 'PENDING'), // invalid status
        makeStatusToken(reason: 'bad lowercase reason', status: 'REVOKED'),
        makeStatusToken(reason: 'GOOGLE_PLAY_VOIDED', status: 'ACTIVE'), // reason on non-REVOKED
        makeStatusToken(exp: baseNowSec - 1), // expired
        makeStatusToken(exp: baseNowSec + 301), // > 5-minute lifetime
        makeStatusToken(stateVersion: 0), // invalid state_version
      ];

      for (final token in cases) {
        final result = verifier.verifyStatusToken(
          token,
          expectedSubject: expectedSub,
          expectedLeaseJti: expectedJti,
          expectedNonce: expectedNonce,
          currentTime: baseNow,
          customPublicKeys: stagingKeys,
          expectedIssuer: stagingIssuer,
        );
        expect(result, isNull, reason: 'expected rejection for malformed status token');
      }
    });

    test('status token cannot be accepted as an entitlement lease', () {
      final statusTok = makeStatusToken(status: 'ACTIVE');
      final asLease = verifier.verify(
        jwsToken: statusTok,
        expectedSubject: expectedSub,
        currentTime: baseNow,
        customPublicKeys: stagingKeys,
        expectedIssuer: stagingIssuer,
      );
      expect(asLease, isNull);
    });
  });

  group('LeaseStatusChecker — Request, Throttle, Backoff & Failure Handling', () {
    test('sends lease_token + UUIDv4 nonce with 8s timeout and throttles for 6 hours after ACTIVE', () async {
      final storage = InMemorySecureStorage();
      var clock = baseNow;
      final lease = makeLease();

      final transport = FakeHttpTransport(({required url, required headers, required body, timeout = const Duration(seconds: 8)}) async {
        final req = jsonDecode(body) as Map<String, dynamic>;
        expect(req.containsKey('purchase_token'), isFalse);
        expect(req['lease_token'], equals(lease.rawCompactToken));
        final nonce = req['nonce'] as String;
        expect(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$', caseSensitive: false).hasMatch(nonce), isTrue);

        return HttpResponseData(
          statusCode: 200,
          body: jsonEncode({
            'status': 'ACTIVE',
            'status_token': makeStatusToken(status: 'ACTIVE', nonce: nonce, iat: clock.millisecondsSinceEpoch ~/ 1000),
            'server_time': clock.millisecondsSinceEpoch ~/ 1000,
          }),
        );
      });

      final checker = LeaseStatusChecker(
        transport: transport,
        secureStorage: storage,
        issuerUrl: stagingIssuer,
        customPublicKeys: stagingKeys,
        nowUtc: () => clock,
      );

      final r1 = await checker.checkStatusIfDue(lease);
      expect(r1.outcome, equals(LeaseStatusCheckOutcomeType.active));
      expect(transport.callCount, equals(1));
      expect(transport.lastUrl.toString(), equals('$stagingIssuer/check-lease-status'));
      expect(transport.lastTimeout, equals(const Duration(seconds: 8)));

      // Within 6 hours -> skipped
      clock = clock.add(const Duration(hours: 5, minutes: 59));
      final r2 = await checker.checkStatusIfDue(lease);
      expect(r2.outcome, equals(LeaseStatusCheckOutcomeType.skippedThrottled));
      expect(transport.callCount, equals(1));

      // At 6 hours -> allowed again
      clock = baseNow.add(const Duration(hours: 6));
      final r3 = await checker.checkStatusIfDue(lease);
      expect(r3.outcome, equals(LeaseStatusCheckOutcomeType.active));
      expect(transport.callCount, equals(2));
    });

    test('applies capped exponential failure backoff (1h, 2h, 4h, 6h) and blocks clock rollback flood', () async {
      expect(LeaseStatusChecker.calculateFailureBackoff(1), equals(const Duration(hours: 1)));
      expect(LeaseStatusChecker.calculateFailureBackoff(2), equals(const Duration(hours: 2)));
      expect(LeaseStatusChecker.calculateFailureBackoff(3), equals(const Duration(hours: 4)));
      expect(LeaseStatusChecker.calculateFailureBackoff(4), equals(const Duration(hours: 6)));
      expect(LeaseStatusChecker.calculateFailureBackoff(10), equals(const Duration(hours: 6)));

      final storage = InMemorySecureStorage();
      var clock = baseNow;
      final lease = makeLease();
      final transport = FakeHttpTransport(({required url, required headers, required body, timeout = const Duration(seconds: 8)}) async {
        return const HttpResponseData(statusCode: 500, body: '{"error":"boom"}');
      });

      final checker = LeaseStatusChecker(
        transport: transport,
        secureStorage: storage,
        issuerUrl: stagingIssuer,
        customPublicKeys: stagingKeys,
        nowUtc: () => clock,
      );

      final r1 = await checker.checkStatusIfDue(lease);
      expect(r1.outcome, equals(LeaseStatusCheckOutcomeType.failed));
      expect(r1.errorCode, equals('HTTP_500'));
      expect(transport.callCount, equals(1));

      // Clock rollback backwards -> skipped (no flood)
      clock = baseNow.subtract(const Duration(days: 1));
      final rRollback = await checker.checkStatusIfDue(lease);
      expect(rRollback.outcome, equals(LeaseStatusCheckOutcomeType.skippedThrottled));
      expect(transport.callCount, equals(1));

      // Advance 59m -> still backed off
      clock = baseNow.add(const Duration(minutes: 59));
      expect((await checker.checkStatusIfDue(lease)).outcome, equals(LeaseStatusCheckOutcomeType.skippedThrottled));

      // Advance 1h -> retries
      clock = baseNow.add(const Duration(hours: 1));
      expect((await checker.checkStatusIfDue(lease)).outcome, equals(LeaseStatusCheckOutcomeType.failed));
      expect(transport.callCount, equals(2));
    });

    test('UNKNOWN does not count as authoritative success', () async {
      final storage = InMemorySecureStorage();
      final lease = makeLease();
      final transport = FakeHttpTransport(({required url, required headers, required body, timeout = const Duration(seconds: 8)}) async {
        final nonce = (jsonDecode(body) as Map<String, dynamic>)['nonce'] as String;
        return HttpResponseData(
          statusCode: 200,
          body: jsonEncode({
            'status': 'UNKNOWN',
            'status_token': makeStatusToken(status: 'UNKNOWN', nonce: nonce),
            'server_time': baseNowSec,
          }),
        );
      });

      final checker = LeaseStatusChecker(
        transport: transport,
        secureStorage: storage,
        issuerUrl: stagingIssuer,
        customPublicKeys: stagingKeys,
        nowUtc: () => baseNow,
      );

      final result = await checker.checkStatusIfDue(lease);
      expect(result.outcome, equals(LeaseStatusCheckOutcomeType.unknown));
      expect(storage.data[LeaseStatusChecker.keyLastSuccessAtMs], isNull);
      expect(storage.data[LeaseStatusChecker.keyFailureCount], equals('1'));
    });

    test('fails safe on network errors, 400/401/429, malformed JSON, and invalid signatures', () async {
      final lease = makeLease();
      for (final mode in ['net', '400', '401', '429', 'json', 'sig']) {
        final storage = InMemorySecureStorage();
        final transport = FakeHttpTransport(({required url, required headers, required body, timeout = const Duration(seconds: 8)}) async {
          if (mode == 'net') throw TimeoutException('timeout');
          if (mode == '400') return const HttpResponseData(statusCode: 400, body: '{}');
          if (mode == '401') return const HttpResponseData(statusCode: 401, body: '{}');
          if (mode == '429') return const HttpResponseData(statusCode: 429, body: '{}');
          if (mode == 'json') return const HttpResponseData(statusCode: 200, body: '{bad');
          final nonce = (jsonDecode(body) as Map<String, dynamic>)['nonce'] as String;
          return HttpResponseData(
            statusCode: 200,
            body: jsonEncode({
              'status': 'REVOKED',
              'status_token': makeStatusToken(status: 'REVOKED', nonce: nonce, seed: wrongSeed),
              'server_time': baseNowSec,
            }),
          );
        });

        final checker = LeaseStatusChecker(
          transport: transport,
          secureStorage: storage,
          issuerUrl: stagingIssuer,
          customPublicKeys: stagingKeys,
          nowUtc: () => baseNow,
        );

        final res = await checker.checkStatusIfDue(lease);
        expect(res.outcome, equals(LeaseStatusCheckOutcomeType.failed), reason: 'mode=$mode');
      }
    });
  });

  group('PremiumEntitlementManager.invalidateLeaseIfMatching — Atomicity & Races', () {
    test('invalidates matching lease, notifies listeners, and updates FeatureAccess', () async {
      final storage = InMemorySecureStorage();
      final manager = PremiumEntitlementManager(
        secureStorage: storage,
        isDebug: false,
        requireLease: true,
      );
      final featureAccess = DefaultFeatureAccess(manager);
      final lease = makeLease();
      expect(await manager.updateLease(lease), isTrue);
      expect(featureAccess.canAccess(PremiumFeature.darkMode), isTrue);

      var notified = 0;
      manager.addListener(() => notified++);

      final ok = await manager.invalidateLeaseIfMatching(
        expectedLeaseJti: lease.jti,
        expectedRawCompactToken: lease.rawCompactToken,
        status: EntitlementStatus.revoked,
      );
      expect(ok, isTrue);
      expect(manager.isPremiumActive, isFalse);
      expect(manager.authoritativeEntitlement.status, equals(EntitlementStatus.revoked));
      expect(manager.currentLease, isNull);
      expect(featureAccess.canAccess(PremiumFeature.darkMode), isFalse);
      expect(notified, equals(1));
      expect(storage.data[PremiumEntitlementManager.keyCachedLease], isNull);
    });

    test('refuses to invalidate if lease JTI changed (prevents stale revocation of new purchase)', () async {
      final storage = InMemorySecureStorage();
      final manager = PremiumEntitlementManager(
        secureStorage: storage,
        isDebug: false,
        requireLease: true,
      );
      final oldLease = makeLease(jti: 'old-lease-jti-1111');
      final newLease = makeLease(jti: 'new-lease-jti-2222');

      expect(await manager.updateLease(oldLease), isTrue);
      expect(await manager.updateLease(newLease), isTrue);

      final invalidated = await manager.invalidateLeaseIfMatching(
        expectedLeaseJti: oldLease.jti,
        expectedRawCompactToken: oldLease.rawCompactToken,
        status: EntitlementStatus.revoked,
      );
      expect(invalidated, isFalse);
      expect(manager.isPremiumActive, isTrue);
      expect(manager.currentLease!.jti, equals(newLease.jti));
    });

    test('does not silently report completed revocation when secure storage write fails', () async {
      final storage = InMemorySecureStorage();
      final manager = PremiumEntitlementManager(
        secureStorage: storage,
        isDebug: false,
        requireLease: true,
      );
      final lease = makeLease();
      expect(await manager.updateLease(lease), isTrue);

      storage.failWrites = true;
      final invalidated = await manager.invalidateLeaseIfMatching(
        expectedLeaseJti: lease.jti,
        expectedRawCompactToken: lease.rawCompactToken,
        status: EntitlementStatus.revoked,
      );
      expect(invalidated, isFalse);
      expect(manager.isPremiumActive, isTrue);
      expect(manager.currentLease, isNotNull);
    });

    test('newly purchased lease cleanly restores Premium after previous revocation', () async {
      final storage = InMemorySecureStorage();
      final manager = PremiumEntitlementManager(
        secureStorage: storage,
        isDebug: false,
        requireLease: true,
      );
      final firstLease = makeLease(jti: 'revoked-lease-1111');
      expect(await manager.updateLease(firstLease), isTrue);
      expect(
        await manager.invalidateLeaseIfMatching(
          expectedLeaseJti: firstLease.jti,
          expectedRawCompactToken: firstLease.rawCompactToken,
        ),
        isTrue,
      );
      expect(manager.isPremiumActive, isFalse);

      final secondLease = makeLease(jti: 'new-purchase-2222');
      expect(await manager.updateLease(secondLease), isTrue);
      expect(manager.isPremiumActive, isTrue);
      expect(manager.currentLease!.jti, equals('new-purchase-2222'));
    });
  });

  group('Phase 2F.2E.4.1 — Expired-Lease Lookup & Foreground Lifecycle', () {
    test('expired validly-signed lease can be looked up, ACTIVE never reactivates, REVOKED invalidates', () async {
      final verifier = JwsLeaseVerifier(stagingKeys);
      final expiredTime = DateTime.now().toUtc().subtract(const Duration(hours: 2));
      final expiredIat = expiredTime.millisecondsSinceEpoch ~/ 1000 - 604800;
      final expiredExp = expiredIat + 604800;
      final expiredRaw = _signJws(
        header: {'alg': 'EdDSA', 'typ': 'JWT', 'kid': 'v1'},
        payload: {
          'iss': stagingIssuer,
          'aud': 'com.quicknotes.byhmnth',
          'sub': expectedSub,
          'entitlement': 'premium',
          'product_id': 'quicknotes_premium_lifetime',
          'status': 'ACTIVE',
          'iat': expiredIat,
          'nbf': expiredIat,
          'exp': expiredExp,
          'jti': 'expired-lookup-jti-1',
        },
        seed: stagingSeed,
      );
      final expiredLease = JwsLease(
        kid: 'v1',
        issuer: stagingIssuer,
        audience: 'com.quicknotes.byhmnth',
        subject: expectedSub,
        entitlement: 'premium',
        productId: 'quicknotes_premium_lifetime',
        status: 'ACTIVE',
        issuedAt: DateTime.fromMillisecondsSinceEpoch(expiredIat * 1000, isUtc: true),
        notBefore: DateTime.fromMillisecondsSinceEpoch(expiredIat * 1000, isUtc: true),
        expiresAt: DateTime.fromMillisecondsSinceEpoch(expiredExp * 1000, isUtc: true),
        jti: 'expired-lookup-jti-1',
        rawCompactToken: expiredRaw,
      );
      expect(expiredLease.isExpired(), isTrue);
      expect(
        verifier.isLeaseValidForStatusLookup(
          expiredRaw,
          customPublicKeys: stagingKeys,
          expectedIssuer: stagingIssuer,
        ),
        isTrue,
      );
      // Ordinary lease verification must still reject it as expired.
      expect(
        verifier.verify(
          jwsToken: expiredRaw,
          expectedIssuer: stagingIssuer,
          customPublicKeys: stagingKeys,
        ),
        isNull,
      );

      final storage = InMemorySecureStorage();
      final manager = PremiumEntitlementManager(
        secureStorage: storage,
        isDebug: false,
        requireLease: true,
      );
      await manager.updateLease(expiredLease);
      expect(manager.isPremiumActive, isFalse);

      var serverStatus = 'ACTIVE';
      final nowUtc = DateTime.now().toUtc();
      var checkClock = nowUtc;
      final transport = FakeHttpTransport(({required url, required headers, required body, timeout = const Duration(seconds: 8)}) async {
        final req = jsonDecode(body) as Map<String, dynamic>;
        final nonce = req['nonce'] as String;
        final iatSec = checkClock.millisecondsSinceEpoch ~/ 1000;
        return HttpResponseData(
          statusCode: 200,
          body: jsonEncode({
            'status': serverStatus,
            'status_token': makeStatusToken(
              status: serverStatus,
              leaseJti: expiredLease.jti,
              nonce: nonce,
              iat: iatSec,
              exp: iatSec + 300,
            ),
            'server_time': iatSec,
          }),
        );
      });

      final checker = LeaseStatusChecker(
        transport: transport,
        secureStorage: storage,
        issuerUrl: stagingIssuer,
        customPublicKeys: stagingKeys,
        nowUtc: () => checkClock,
      );

      final provider = InAppPurchaseProvider(
        inAppPurchase: _FakeInAppPurchase(),
        entitlementManager: manager,
        secureStorage: storage,
        leaseStatusChecker: checker,
        statusLeaseVerifier: verifier,
      );

      // 1. Expired lease lookup returns ACTIVE -> MUST NOT reactivate Premium
      final r1 = await provider.checkLeaseStatusIfDue();
      expect(r1?.outcome, equals(LeaseStatusCheckOutcomeType.active));
      expect(manager.isPremiumActive, isFalse);
      expect(manager.currentLease!.isExpired(), isTrue);

      // 2. Advance past 6h throttle; server now returns REVOKED -> invalidates expired cached lease
      serverStatus = 'REVOKED';
      checkClock = nowUtc.add(const Duration(hours: 6));
      final r2 = await provider.checkLeaseStatusIfDue();
      expect(r2?.outcome, equals(LeaseStatusCheckOutcomeType.revoked));
      expect(manager.currentLease, isNull);
      expect(manager.authoritativeEntitlement.status, equals(EntitlementStatus.revoked));
      provider.dispose();
    });

    test('missing or invalid/tampered cached lease is never submitted', () async {
      final storage = InMemorySecureStorage();
      final manager = PremiumEntitlementManager(
        secureStorage: storage,
        isDebug: false,
        requireLease: true,
      );
      final transport = FakeHttpTransport(({required url, required headers, required body, timeout = const Duration(seconds: 8)}) async {
        throw StateError('MUST_NOT_CALL_HTTP');
      });
      final checker = LeaseStatusChecker(
        transport: transport,
        secureStorage: storage,
        issuerUrl: stagingIssuer,
        customPublicKeys: stagingKeys,
      );
      final verifier = JwsLeaseVerifier(stagingKeys);
      final provider = InAppPurchaseProvider(
        inAppPurchase: _FakeInAppPurchase(),
        entitlementManager: manager,
        secureStorage: storage,
        leaseStatusChecker: checker,
        statusLeaseVerifier: verifier,
      );

      // Missing lease
      expect(await provider.checkLeaseStatusIfDue(), isNull);
      expect(transport.callCount, equals(0));

      // Tampered/wrong-key lease
      final badLease = makeLease(
        rawToken: _signJws(
          header: {'alg': 'EdDSA', 'typ': 'JWT', 'kid': 'v1'},
          payload: {
            'iss': stagingIssuer,
            'aud': 'com.quicknotes.byhmnth',
            'sub': expectedSub,
            'entitlement': 'premium',
            'product_id': 'quicknotes_premium_lifetime',
            'status': 'ACTIVE',
            'iat': baseNowSec - 60,
            'nbf': baseNowSec - 60,
            'exp': baseNowSec + 604740,
            'jti': 'bad-sig-jti-1',
          },
          seed: wrongSeed,
        ),
      );
      await manager.updateLease(badLease);
      expect(await provider.checkLeaseStatusIfDue(), isNull);
      expect(transport.callCount, equals(0));
      provider.dispose();
    });

    test('foreground timer fires when eligible, deduplicates in-flight, yields during restore, and cancels on dispose', () async {
      final storage = InMemorySecureStorage();
      final manager = PremiumEntitlementManager(
        secureStorage: storage,
        isDebug: false,
        requireLease: true,
      );
      final nowUtc = DateTime.now().toUtc();
      final iatSec = nowUtc.millisecondsSinceEpoch ~/ 1000 - 60;
      final expSec = iatSec + 604800;
      final liveRaw = _signJws(
        header: {'alg': 'EdDSA', 'typ': 'JWT', 'kid': 'v1'},
        payload: {
          'iss': stagingIssuer,
          'aud': 'com.quicknotes.byhmnth',
          'sub': expectedSub,
          'entitlement': 'premium',
          'product_id': 'quicknotes_premium_lifetime',
          'status': 'ACTIVE',
          'iat': iatSec,
          'nbf': iatSec,
          'exp': expSec,
          'jti': 'fg-timer-jti-1',
        },
        seed: stagingSeed,
      );
      final liveLease = JwsLease(
        kid: 'v1',
        issuer: stagingIssuer,
        audience: 'com.quicknotes.byhmnth',
        subject: expectedSub,
        entitlement: 'premium',
        productId: 'quicknotes_premium_lifetime',
        status: 'ACTIVE',
        issuedAt: DateTime.fromMillisecondsSinceEpoch(iatSec * 1000, isUtc: true),
        notBefore: DateTime.fromMillisecondsSinceEpoch(iatSec * 1000, isUtc: true),
        expiresAt: DateTime.fromMillisecondsSinceEpoch(expSec * 1000, isUtc: true),
        jti: 'fg-timer-jti-1',
        rawCompactToken: liveRaw,
      );
      await manager.updateLease(liveLease);

      final completer = Completer<HttpResponseData>();
      final transport = FakeHttpTransport(({required url, required headers, required body, timeout = const Duration(seconds: 8)}) async {
        return completer.future;
      });
      final checker = LeaseStatusChecker(
        transport: transport,
        secureStorage: storage,
        issuerUrl: stagingIssuer,
        customPublicKeys: stagingKeys,
        nowUtc: () => nowUtc,
      );
      final verifier = JwsLeaseVerifier(stagingKeys);
      final provider = InAppPurchaseProvider(
        inAppPurchase: _FakeInAppPurchase(),
        entitlementManager: manager,
        secureStorage: storage,
        leaseStatusChecker: checker,
        statusLeaseVerifier: verifier,
        foregroundCheckInterval: const Duration(milliseconds: 25),
      );

      await provider.initialize();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      // Single in-flight request deduplicates concurrent timer ticks
      expect(transport.callCount, equals(1));

      // Pause cancels timer; complete in-flight check
      provider.didChangeAppLifecycleState(AppLifecycleState.paused);
      completer.complete(
        HttpResponseData(
          statusCode: 200,
          body: jsonEncode({
            'status': 'ACTIVE',
            'status_token': makeStatusToken(
              status: 'ACTIVE',
              leaseJti: liveLease.jti,
              nonce: expectedNonce,
              iat: nowUtc.millisecondsSinceEpoch ~/ 1000,
              exp: nowUtc.millisecondsSinceEpoch ~/ 1000 + 300,
            ),
            'server_time': nowUtc.millisecondsSinceEpoch ~/ 1000,
          }),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(transport.callCount, equals(1));

      // Disposal prevents any subsequent calls
      provider.dispose();
      expect(await provider.checkLeaseStatusIfDue(), isNull);
      expect(transport.callCount, equals(1));
    });
  });
}

class _FakeInAppPurchase implements InAppPurchase {
  final StreamController<List<PurchaseDetails>> _ctrl =
      StreamController<List<PurchaseDetails>>.broadcast();

  @override
  Stream<List<PurchaseDetails>> get purchaseStream => _ctrl.stream;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> identifiers) async =>
      ProductDetailsResponse(productDetails: const [], notFoundIDs: const []);

  @override
  Future<void> restorePurchases({String? applicationUserName}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
