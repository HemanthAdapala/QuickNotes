// test/premium/environment_key_isolation_test.dart
// Phase 2F.2E.8 — Strict production / staging signing-key isolation regression tests.

import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_notes/premium/crypto/ed25519.dart';
import 'package:quick_notes/premium/jws_lease_verifier.dart';
import 'package:quick_notes/premium/premium_config.dart';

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
  const prodIssuer = PremiumBackendConfig.productionIssuerUrl;
  const stagingIssuer = PremiumBackendConfig.stagingIssuerUrl;
  const unknownIssuer = 'https://evil-or-unknown.example.com';
  const sub = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  const jti = '11111111-2222-4333-8444-555555555555';
  const nonce = '550e8400-e29b-41d4-a716-446655440000';
  final now = DateTime.utc(2026, 12, 24, 12, 0, 0);
  final nowSec = now.millisecondsSinceEpoch ~/ 1000;
  final dummySeed = Uint8List.fromList(List.generate(32, (i) => i + 11));

  // Verifier with NO customPublicKeys — exercises the exact default
  // PremiumBackendConfig.publicKeyForIssuer isolation boundary.
  const verifier = JwsLeaseVerifier();

  String makeLease({required String kid, required String iss}) => _signJws(
        header: {'alg': 'EdDSA', 'typ': 'JWT', 'kid': kid},
        payload: {
          'iss': iss,
          'aud': PremiumBackendConfig.expectedAudience,
          'sub': sub,
          'entitlement': 'premium',
          'product_id': PremiumBackendConfig.expectedProductId,
          'status': 'ACTIVE',
          'iat': nowSec - 60,
          'nbf': nowSec - 60,
          'exp': nowSec - 60 + 604800,
          'jti': jti,
        },
        seed: dummySeed,
      );

  String makeStatus({required String kid, required String iss}) => _signJws(
        header: {'alg': 'EdDSA', 'typ': 'status+jwt', 'kid': kid},
        payload: {
          'iss': iss,
          'aud': PremiumBackendConfig.expectedAudience,
          'sub': sub,
          'lease_jti': jti,
          'nonce': nonce,
          'typ': 'status+jwt',
          'status': 'ACTIVE',
          'reason': null,
          'state_version': 1,
          'iat': nowSec,
          'exp': nowSec + 300,
        },
        seed: dummySeed,
      );

  group('PremiumBackendConfig.publicKeyForIssuer', () {
    test('allows only prod-v1 for production issuer', () {
      expect(
        PremiumBackendConfig.publicKeyForIssuer(issuer: prodIssuer, kid: 'prod-v1'),
        equals(PremiumBackendConfig.trustedPublicKeys['prod-v1']),
      );
      expect(
        PremiumBackendConfig.publicKeyForIssuer(issuer: prodIssuer, kid: 'v1'),
        isNull,
      );
      expect(
        PremiumBackendConfig.publicKeyForIssuer(issuer: prodIssuer, kid: 'unknown'),
        isNull,
      );
    });

    test('allows only v1 for staging issuer', () {
      expect(
        PremiumBackendConfig.publicKeyForIssuer(issuer: stagingIssuer, kid: 'v1'),
        equals(PremiumBackendConfig.trustedPublicKeys['v1']),
      );
      expect(
        PremiumBackendConfig.publicKeyForIssuer(issuer: stagingIssuer, kid: 'prod-v1'),
        isNull,
      );
      expect(
        PremiumBackendConfig.publicKeyForIssuer(issuer: stagingIssuer, kid: 'unknown'),
        isNull,
      );
    });

    test('fails closed for unknown issuer regardless of key ID', () {
      expect(
        PremiumBackendConfig.publicKeyForIssuer(issuer: unknownIssuer, kid: 'prod-v1'),
        isNull,
      );
      expect(
        PremiumBackendConfig.publicKeyForIssuer(issuer: unknownIssuer, kid: 'v1'),
        isNull,
      );
      expect(
        PremiumBackendConfig.publicKeyForIssuer(issuer: '', kid: 'prod-v1'),
        isNull,
      );
    });
  });

  group('JwsLeaseVerifier cross-environment rejection (default pinned keys)', () {
    test('rejects staging key v1 with production issuer on lease, lookup, and status paths', () {
      final lease = makeLease(kid: 'v1', iss: prodIssuer);
      expect(
        verifier.verifyLease(lease, expectedIssuer: prodIssuer, currentTime: now),
        isNull,
      );
      expect(
        verifier.isLeaseValidForStatusLookup(lease, expectedIssuer: prodIssuer),
        isFalse,
      );
      final status = makeStatus(kid: 'v1', iss: prodIssuer);
      expect(
        verifier.verifyStatusToken(
          status,
          expectedSubject: sub,
          expectedLeaseJti: jti,
          expectedNonce: nonce,
          expectedIssuer: prodIssuer,
          currentTime: now,
        ),
        isNull,
      );
    });

    test('rejects production key prod-v1 with staging issuer on lease, lookup, and status paths', () {
      final lease = makeLease(kid: 'prod-v1', iss: stagingIssuer);
      expect(
        verifier.verifyLease(lease, expectedIssuer: stagingIssuer, currentTime: now),
        isNull,
      );
      expect(
        verifier.isLeaseValidForStatusLookup(lease, expectedIssuer: stagingIssuer),
        isFalse,
      );
      final status = makeStatus(kid: 'prod-v1', iss: stagingIssuer);
      expect(
        verifier.verifyStatusToken(
          status,
          expectedSubject: sub,
          expectedLeaseJti: jti,
          expectedNonce: nonce,
          expectedIssuer: stagingIssuer,
          currentTime: now,
        ),
        isNull,
      );
    });

    test('rejects unknown issuer with both prod-v1 and v1 keys', () {
      for (final kid in ['prod-v1', 'v1', 'unknown-kid']) {
        final lease = makeLease(kid: kid, iss: unknownIssuer);
        expect(
          verifier.verifyLease(lease, expectedIssuer: unknownIssuer, currentTime: now),
          isNull,
        );
        expect(
          verifier.isLeaseValidForStatusLookup(lease, expectedIssuer: unknownIssuer),
          isFalse,
        );
        final status = makeStatus(kid: kid, iss: unknownIssuer);
        expect(
          verifier.verifyStatusToken(
            status,
            expectedSubject: sub,
            expectedLeaseJti: jti,
            expectedNonce: nonce,
            expectedIssuer: unknownIssuer,
            currentTime: now,
          ),
          isNull,
        );
      }
    });
  });
}
