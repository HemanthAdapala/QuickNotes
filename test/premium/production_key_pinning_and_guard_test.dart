import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_notes/premium/crypto/ed25519.dart';
import 'package:quick_notes/premium/jws_lease_verifier.dart';
import 'package:quick_notes/premium/premium_config.dart';

void main() {
  const approvedProdIssuer =
      'https://quicknotes-entitlements.hemanth1-adapala.workers.dev';
  const approvedProdKeyId = 'prod-v1';
  const approvedProdPublicKey =
      '7kZXAqhx2swXaGGhY/tu4PHQLtM7zVUoMoIQpFstsoc=';
  const stagingKeyId = 'v1';
  const stagingPublicKey =
      'E3XUIUC7AqNxLreAd0EnnNb7xyDlC6RZGGvPVE+Q3TU=';

  group('Phase 2E.3C — Production Public-Key Pinning', () {
    test('registers exact approved prod-v1 Ed25519 public key (32 raw bytes)', () {
      expect(PremiumBackendConfig.productionKeyId, equals(approvedProdKeyId));
      expect(PremiumBackendConfig.productionIssuerUrl, equals(approvedProdIssuer));
      expect(PremiumBackendConfig.trustedPublicKeys[approvedProdKeyId],
          equals(approvedProdPublicKey));
      expect(PremiumBackendConfig.productionPublicKey,
          equals(approvedProdPublicKey));
      expect(base64Decode(approvedProdPublicKey).length, equals(32));
    });

    test('preserves staging v1 public key intact and distinct from prod-v1', () {
      expect(PremiumBackendConfig.trustedPublicKeys[stagingKeyId],
          equals(stagingPublicKey));
      expect(PremiumBackendConfig.trustedPublicKeys[approvedProdKeyId],
          isNot(equals(stagingPublicKey)));
    });

    test('rejects unknown signing key IDs', () {
      expect(PremiumBackendConfig.trustedPublicKeys['unknown-kid'], isNull);
      expect(PremiumBackendConfig.trustedPublicKeys['prod-v999'], isNull);
    });
  });

  group('Phase 2E.3C — JWS Lease Signature Verification', () {
    const verifier = JwsLeaseVerifier();
    final testSeed = Uint8List.fromList(List.generate(32, (i) => i * 7 + 3));
    final testPub = base64Encode(Ed25519.publicKeyFromSeed(testSeed));
    final wrongSeed = Uint8List.fromList(List.generate(32, (i) => i * 11 + 5));
    final wrongPub = base64Encode(Ed25519.publicKeyFromSeed(wrongSeed));

    String b64Url(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

    String signJws({
      required String kid,
      required Uint8List seed,
    }) {
      final nowSec = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
      final header = {'alg': 'EdDSA', 'typ': 'JWT', 'kid': kid};
      final payload = {
        'iss': approvedProdIssuer,
        'aud': PremiumBackendConfig.expectedAudience,
        'sub': 'sha256_test_token_hash',
        'entitlement': 'premium',
        'product_id': PremiumBackendConfig.expectedProductId,
        'status': 'ACTIVE',
        'iat': nowSec,
        'nbf': nowSec,
        'exp': nowSec + 604800,
        'jti': 'lease-test-id',
      };
      final headerB64 = b64Url(utf8.encode(jsonEncode(header)));
      final payloadB64 = b64Url(utf8.encode(jsonEncode(payload)));
      final sig = Ed25519.sign(
        seed: seed,
        message: Uint8List.fromList(ascii.encode('$headerB64.$payloadB64')),
      );
      return '$headerB64.$payloadB64.${b64Url(sig)}';
    }

    test('accepts valid production-style signature for prod-v1', () {
      final jws = signJws(kid: approvedProdKeyId, seed: testSeed);
      final lease = verifier.verify(
        jwsToken: jws,
        expectedIssuer: approvedProdIssuer,
        expectedSubject: 'sha256_test_token_hash',
        customPublicKeys: {approvedProdKeyId: testPub},
      );
      expect(lease, isNotNull);
      expect(lease!.kid, equals(approvedProdKeyId));
    });

    test('rejects tampered signature', () {
      final jws = signJws(kid: approvedProdKeyId, seed: testSeed);
      final parts = jws.split('.');
      final sigBytes = base64Url.decode(base64Url.normalize(parts[2]));
      sigBytes[0] ^= 0xFF;
      final tampered = '${parts[0]}.${parts[1]}.${b64Url(sigBytes)}';

      final lease = verifier.verify(
        jwsToken: tampered,
        expectedIssuer: approvedProdIssuer,
        customPublicKeys: {approvedProdKeyId: testPub},
      );
      expect(lease, isNull);
    });

    test('rejects signature verified against wrong public key', () {
      final jws = signJws(kid: approvedProdKeyId, seed: testSeed);
      final lease = verifier.verify(
        jwsToken: jws,
        expectedIssuer: approvedProdIssuer,
        customPublicKeys: {approvedProdKeyId: wrongPub},
      );
      expect(lease, isNull);
    });

    test('rejects unknown signing key ID even with valid Ed25519 signature', () {
      final jws = signJws(kid: 'unknown-kid', seed: testSeed);
      final lease = verifier.verify(
        jwsToken: jws,
        expectedIssuer: approvedProdIssuer,
        customPublicKeys: {approvedProdKeyId: testPub},
      );
      expect(lease, isNull);
    });
  });

  group('Phase 2E.3C — Release Build Guard Script', () {
    ProcessResult runGuard(String? issuerUrl) {
      final env = Map<String, String>.from(Platform.environment);
      if (issuerUrl == null) {
        env.remove('PREMIUM_ISSUER_URL');
      } else {
        env['PREMIUM_ISSUER_URL'] = issuerUrl;
      }
      return Process.runSync(
        'powershell.exe',
        [
          '-NoProfile',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          'scripts/build_release.ps1',
          '-ValidateOnly',
        ],
        environment: env,
      );
    }

    test('accepts exact approved production HTTPS issuer', () {
      final res = runGuard(approvedProdIssuer);
      expect(res.exitCode, equals(0));
      expect(res.stdout.toString(), contains('RELEASE BUILD GUARD PASSED'));
    });

    test('rejects missing issuer URL', () {
      expect(runGuard(null).exitCode, isNot(equals(0)));
    });

    test('rejects empty issuer URL', () {
      expect(runGuard('   ').exitCode, isNot(equals(0)));
    });

    test('rejects staging issuer URL', () {
      final res = runGuard(
          'https://quicknotes-entitlements-staging.hemanth1-adapala.workers.dev');
      expect(res.exitCode, isNot(equals(0)));
    });

    test('rejects localhost URL', () {
      expect(runGuard('https://localhost:8787').exitCode, isNot(equals(0)));
    });

    test('rejects insecure HTTP URL', () {
      expect(
        runGuard('http://quicknotes-entitlements.hemanth1-adapala.workers.dev')
            .exitCode,
        isNot(equals(0)),
      );
    });

    test('rejects placeholder URL', () {
      expect(
        runGuard('https://quicknotes-entitlements.placeholder.workers.dev')
            .exitCode,
        isNot(equals(0)),
      );
    });
  });
}
