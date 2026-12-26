// lib/premium/jws_lease_verifier.dart
// Strict client-side verification for Ed25519 compact JWS entitlement leases

import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'crypto/ed25519.dart';
import 'jws_lease.dart';
import 'premium_config.dart';

class JwsLeaseVerifier {
  static const int maxStatusTokenLifetimeSec = 300; // 5 minutes
  static final RegExp _reasonCodePattern = RegExp(r'^[A-Z0-9_]{1,64}$');

  final Map<String, String>? _trustedPublicKeys;

  const JwsLeaseVerifier([this._trustedPublicKeys]);

  /// Centralized environment-aware key resolution.
  ///
  /// When explicit [customPublicKeys] (or instance [_trustedPublicKeys]) are
  /// provided (e.g., isolated unit tests), lookup uses that scoped map.
  /// Otherwise, delegates to [PremiumBackendConfig.publicKeyForIssuer] so
  /// production accepts ONLY `prod-v1`, staging accepts ONLY `v1`, and any
  /// unknown issuer fails closed with `null`.
  String? _resolvePinnedPublicKey({
    required String kid,
    required String expectedIssuer,
    Map<String, String>? customPublicKeys,
  }) {
    if (customPublicKeys != null) {
      return customPublicKeys[kid];
    }
    if (_trustedPublicKeys != null) {
      return _trustedPublicKeys![kid];
    }
    return PremiumBackendConfig.publicKeyForIssuer(
      issuer: expectedIssuer,
      kid: kid,
    );
  }

  /// Computes SHA-256 hex digest of a string.
  static String sha256Hex(String input) {
    return sha256.convert(utf8.encode(input)).toString();
  }

  /// Alias for [verifyLease] with named parameters.
  JwsLease? verify({
    required String jwsToken,
    String? expectedSubject,
    DateTime? currentTime,
    Map<String, String>? customPublicKeys,
    String? expectedIssuer,
  }) {
    return verifyLease(
      jwsToken,
      expectedTokenHash: expectedSubject,
      currentTime: currentTime,
      customPublicKeys: customPublicKeys ?? _trustedPublicKeys,
      expectedIssuer: expectedIssuer,
    );
  }

  /// Decodes a base64url string into bytes.
  static Uint8List _base64UrlDecode(String source) {
    var normalized = source.replaceAll('-', '+').replaceAll('_', '/');
    while (normalized.length % 4 != 0) {
      normalized += '=';
    }
    return Uint8List.fromList(base64Decode(normalized));
  }

  /// Verifies and decodes an Ed25519 compact JWS lease token.
  ///
  /// Returns a valid [JwsLease] if the signature, key pinning, and all required
  /// claims pass verification. Returns `null` if the token is invalid, forged,
  /// expired, or unexpected.
  JwsLease? verifyLease(
    String compactJws, {
    String? expectedTokenHash,
    DateTime? currentTime,
    Map<String, String>? customPublicKeys,
    String? expectedIssuer,
  }) {
    try {
      final parts = compactJws.trim().split('.');
      if (parts.length != 3) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Compact JWS must have exactly 3 parts');
        return null;
      }

      final headerStr = utf8.decode(_base64UrlDecode(parts[0]));
      final payloadStr = utf8.decode(_base64UrlDecode(parts[1]));
      final signatureBytes = _base64UrlDecode(parts[2]);

      final Map<String, dynamic> header = jsonDecode(headerStr);
      final Map<String, dynamic> payload = jsonDecode(payloadStr);

      // 1. Strict Algorithm and Type Allowlisting
      if (header['alg'] != 'EdDSA') {
        if (kDebugMode) print('JWS LEASE [Rejected]: Unsupported algorithm "${header['alg']}". Expected "EdDSA".');
        return null;
      }
      if (header['typ'] != 'JWT') {
        if (kDebugMode) print('JWS LEASE [Rejected]: Unsupported typ "${header['typ']}". Expected "JWT".');
        return null;
      }

      // 2. Resolve Environment-Pinned Public Key by Key ID (`kid`) and expected issuer
      final kid = header['kid'] as String?;
      if (kid == null || kid.isEmpty) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Missing "kid" in JWS protected header');
        return null;
      }

      final targetIssuer = expectedIssuer ?? PremiumBackendConfig.issuerUrl;
      final publicKeyBase64 = _resolvePinnedPublicKey(
        kid: kid,
        expectedIssuer: targetIssuer,
        customPublicKeys: customPublicKeys,
      );
      if (publicKeyBase64 == null) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Key ID "$kid" not permitted for target issuer');
        return null;
      }

      final publicKeyBytes = base64Decode(publicKeyBase64);

      // 3. Verify Ed25519 Cryptographic Signature over `ASCII(header) + '.' + ASCII(payload)`
      final signingInputBytes = Uint8List.fromList(ascii.encode('${parts[0]}.${parts[1]}'));
      final isValidSig = Ed25519.verify(
        publicKey: Uint8List.fromList(publicKeyBytes),
        message: signingInputBytes,
        signature: signatureBytes,
      );

      if (!isValidSig) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Cryptographic Ed25519 signature verification failed');
        return null;
      }

      // 4. Validate Required Claims
      final issuer = payload['iss'] as String? ?? '';
      if (targetIssuer.isNotEmpty && issuer != targetIssuer) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Issuer mismatch. Got "$issuer", expected "$targetIssuer".');
        return null;
      }

      final audience = payload['aud'] as String? ?? '';
      if (audience != PremiumBackendConfig.expectedAudience) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Audience mismatch. Got "$audience".');
        return null;
      }

      final subject = payload['sub'] as String? ?? '';
      if (expectedTokenHash != null && subject != expectedTokenHash) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Subject token hash mismatch.');
        return null;
      }

      if (payload['entitlement'] != 'premium') {
        if (kDebugMode) print('JWS LEASE [Rejected]: Entitlement claim is not "premium".');
        return null;
      }

      if (payload['product_id'] != PremiumBackendConfig.expectedProductId) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Product ID mismatch.');
        return null;
      }

      if (payload['status'] != 'ACTIVE') {
        if (kDebugMode) print('JWS LEASE [Rejected]: Lease status is not "ACTIVE".');
        return null;
      }

      // 5. Temporal Claims Validation
      final now = (currentTime ?? DateTime.now().toUtc());
      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      final skewSec = PremiumBackendConfig.clockSkewTolerance.inSeconds;

      final iat = (payload['iat'] as num? ?? 0).toInt();
      final nbf = (payload['nbf'] as num? ?? 0).toInt();
      final exp = (payload['exp'] as num? ?? 0).toInt();

      if (iat <= 0 || nbf <= 0 || exp <= 0) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Missing or non-positive temporal claims.');
        return null;
      }

      // Reject invalid or inconsistent temporal claims
      if (exp <= iat) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Invalid temporal interval (exp <= iat).');
        return null;
      }

      if (nbf > exp) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Invalid temporal interval (nbf > exp).');
        return null;
      }

      // Validate relationship between iat and exp against approved 7-day maximum (604,800 seconds).
      // Clock skew must not become a loophole for accepting materially overlong leases.
      final maxLifetimeSec = PremiumBackendConfig.leaseLifetime.inSeconds;
      if ((exp - iat) > maxLifetimeSec) {
        if (kDebugMode) {
          print('JWS LEASE [Rejected]: Declared lease duration (${exp - iat}s) exceeds 7-day maximum (${maxLifetimeSec}s).');
        }
        return null;
      }

      if (iat > nowSec + skewSec) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Token iat is in the future.');
        return null;
      }
      if (nbf > nowSec + skewSec) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Token is not yet valid (nbf).');
        return null;
      }
      if (exp <= nowSec) {
        if (kDebugMode) print('JWS LEASE [Rejected]: Token has expired.');
        return null;
      }

      // Construct verified lease
      return JwsLease(
        kid: kid,
        issuer: issuer,
        audience: audience,
        subject: subject,
        entitlement: payload['entitlement'] as String,
        productId: payload['product_id'] as String,
        status: payload['status'] as String,
        issuedAt: DateTime.fromMillisecondsSinceEpoch(iat * 1000, isUtc: true),
        notBefore: DateTime.fromMillisecondsSinceEpoch(nbf * 1000, isUtc: true),
        expiresAt: DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true),
        jti: payload['jti'] as String? ?? '',
        rawCompactToken: compactJws,
      );
    } catch (e) {
      if (kDebugMode) print('JWS LEASE [Exception]: Failed to verify lease: $e');
      return null;
    }
  }

  /// Verifies that a cached compact JWS lease is genuinely signed by this app
  /// and structurally valid for a **read-only status lookup** (`POST /check-lease-status`).
  ///
  /// Unlike [verifyLease], this intentionally permits an already-expired `exp`
  /// timestamp so expired leases can still query server-side revocation status.
  /// It must NEVER be used to grant, renew, or extend Premium access.
  bool isLeaseValidForStatusLookup(
    String compactJws, {
    Map<String, String>? customPublicKeys,
    String? expectedIssuer,
  }) {
    try {
      final parts = compactJws.trim().split('.');
      if (parts.length != 3 || parts.any((p) => p.isEmpty)) return false;

      final header = jsonDecode(utf8.decode(_base64UrlDecode(parts[0])));
      final payload = jsonDecode(utf8.decode(_base64UrlDecode(parts[1])));
      final signatureBytes = _base64UrlDecode(parts[2]);

      if (header is! Map<String, dynamic> || payload is! Map<String, dynamic>) {
        return false;
      }
      if (header['alg'] != 'EdDSA' || header['typ'] != 'JWT') return false;

      final kid = header['kid'];
      if (kid is! String || kid.isEmpty) return false;

      final targetIssuer = expectedIssuer ?? PremiumBackendConfig.issuerUrl;
      final publicKeyBase64 = _resolvePinnedPublicKey(
        kid: kid,
        expectedIssuer: targetIssuer,
        customPublicKeys: customPublicKeys,
      );
      if (publicKeyBase64 == null) return false;

      final publicKeyBytes = base64Decode(publicKeyBase64);
      final signingInputBytes =
          Uint8List.fromList(ascii.encode('${parts[0]}.${parts[1]}'));
      final isValidSig = Ed25519.verify(
        publicKey: Uint8List.fromList(publicKeyBytes),
        message: signingInputBytes,
        signature: signatureBytes,
      );
      if (!isValidSig) return false;

      if (targetIssuer.isNotEmpty && payload['iss'] != targetIssuer) {
        return false;
      }
      if (payload['aud'] != PremiumBackendConfig.expectedAudience) return false;
      if (payload['entitlement'] != 'premium') return false;
      if (payload['product_id'] != PremiumBackendConfig.expectedProductId) {
        return false;
      }
      if (payload['status'] != 'ACTIVE') return false;

      final sub = payload['sub'];
      final jti = payload['jti'];
      if (sub is! String || sub.isEmpty || jti is! String || jti.isEmpty) {
        return false;
      }

      final iat = payload['iat'];
      final nbf = payload['nbf'];
      final exp = payload['exp'];
      if (iat is! int || nbf is! int || exp is! int) return false;
      if (iat <= 0 || nbf <= 0 || exp <= iat || nbf > exp) return false;
      if ((exp - iat) > PremiumBackendConfig.leaseLifetime.inSeconds) {
        return false;
      }

      return true;
    } catch (_) {
      return false;
    }
  }

  /// Verifies a short-lived Ed25519 compact JWS status token (`typ: status+jwt`)
  /// returned by `POST /check-lease-status`.
  ///
  /// Returns a [VerifiedLeaseStatus] only when signature, key pinning,
  /// token type, issuer, audience, subject, `lease_jti`, `nonce`, status,
  /// temporal bounds (max 300s), `state_version`, and reason format all pass.
  /// Returns `null` on any failure or mismatch.
  VerifiedLeaseStatus? verifyStatusToken(
    String compactJws, {
    required String expectedSubject,
    required String expectedLeaseJti,
    required String expectedNonce,
    DateTime? currentTime,
    Map<String, String>? customPublicKeys,
    String? expectedIssuer,
  }) {
    try {
      final parts = compactJws.trim().split('.');
      if (parts.length != 3 || parts.any((p) => p.isEmpty)) {
        return null;
      }

      final headerStr = utf8.decode(_base64UrlDecode(parts[0]));
      final payloadStr = utf8.decode(_base64UrlDecode(parts[1]));
      final signatureBytes = _base64UrlDecode(parts[2]);

      final dynamic rawHeader = jsonDecode(headerStr);
      final dynamic rawPayload = jsonDecode(payloadStr);
      if (rawHeader is! Map<String, dynamic> ||
          rawPayload is! Map<String, dynamic>) {
        return null;
      }

      // 1. Strict algorithm & type separation (rejects ordinary 'JWT' entitlement leases)
      if (rawHeader['alg'] != 'EdDSA' || rawHeader['typ'] != 'status+jwt') {
        return null;
      }

      // 2. Resolve environment-pinned public key strictly bound to expectedIssuer
      final kid = rawHeader['kid'];
      if (kid is! String || kid.isEmpty) {
        return null;
      }
      final targetIssuer = expectedIssuer ?? PremiumBackendConfig.issuerUrl;
      if (targetIssuer.isEmpty) {
        return null;
      }
      final publicKeyBase64 = _resolvePinnedPublicKey(
        kid: kid,
        expectedIssuer: targetIssuer,
        customPublicKeys: customPublicKeys,
      );
      if (publicKeyBase64 == null) {
        return null;
      }

      final publicKeyBytes = base64Decode(publicKeyBase64);

      // 3. Verify Ed25519 signature over ASCII(header).ASCII(payload)
      final signingInputBytes =
          Uint8List.fromList(ascii.encode('${parts[0]}.${parts[1]}'));
      final isValidSig = Ed25519.verify(
        publicKey: Uint8List.fromList(publicKeyBytes),
        message: signingInputBytes,
        signature: signatureBytes,
      );
      if (!isValidSig) {
        return null;
      }

      // 4. Validate identity & binding claims
      if (rawPayload['iss'] != targetIssuer) {
        return null;
      }
      if (rawPayload['aud'] != PremiumBackendConfig.expectedAudience) {
        return null;
      }
      if (rawPayload['typ'] != 'status+jwt') {
        return null;
      }
      if (rawPayload['sub'] != expectedSubject || expectedSubject.isEmpty) {
        return null;
      }
      if (rawPayload['lease_jti'] != expectedLeaseJti ||
          expectedLeaseJti.isEmpty) {
        return null;
      }
      if (rawPayload['nonce'] != expectedNonce || expectedNonce.isEmpty) {
        return null;
      }

      // 5. Status & state_version semantics
      final statusStr = rawPayload['status'];
      final LeaseStatusValue statusValue;
      switch (statusStr) {
        case 'ACTIVE':
          statusValue = LeaseStatusValue.active;
          break;
        case 'REVOKED':
          statusValue = LeaseStatusValue.revoked;
          break;
        case 'UNKNOWN':
          statusValue = LeaseStatusValue.unknown;
          break;
        default:
          return null;
      }

      final rawStateVersion = rawPayload['state_version'];
      int? stateVersion;
      if (statusValue == LeaseStatusValue.unknown) {
        if (rawStateVersion != null) return null;
        stateVersion = null;
      } else {
        if (rawStateVersion is! int || rawStateVersion < 1) return null;
        stateVersion = rawStateVersion;
      }

      // 6. Approved non-sensitive reason format
      final rawReason = rawPayload['reason'];
      String? reason;
      if (rawReason != null) {
        if (rawReason is! String || !_reasonCodePattern.hasMatch(rawReason)) {
          return null;
        }
        if (statusValue != LeaseStatusValue.revoked) {
          return null;
        }
        reason = rawReason;
      }

      // 7. Temporal claims (max 5-minute lifetime, valid against currentTime)
      final rawIat = rawPayload['iat'];
      final rawExp = rawPayload['exp'];
      if (rawIat is! int || rawExp is! int || rawIat <= 0 || rawExp <= rawIat) {
        return null;
      }
      if ((rawExp - rawIat) > maxStatusTokenLifetimeSec) {
        return null;
      }

      final now = currentTime ?? DateTime.now().toUtc();
      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      final skewSec = PremiumBackendConfig.clockSkewTolerance.inSeconds;
      if (rawIat > nowSec + skewSec) {
        return null;
      }
      if (rawExp <= nowSec) {
        return null;
      }

      return VerifiedLeaseStatus(
        kid: kid,
        issuer: rawPayload['iss'] as String,
        audience: rawPayload['aud'] as String,
        subject: expectedSubject,
        leaseJti: expectedLeaseJti,
        nonce: expectedNonce,
        status: statusValue,
        reason: reason,
        stateVersion: stateVersion,
        issuedAt: DateTime.fromMillisecondsSinceEpoch(rawIat * 1000, isUtc: true),
        expiresAt:
            DateTime.fromMillisecondsSinceEpoch(rawExp * 1000, isUtc: true),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Recognized authoritative server status values returned by `/check-lease-status`.
enum LeaseStatusValue {
  active,
  revoked,
  unknown,
}

/// Immutable, cryptographically verified response from `POST /check-lease-status`.
@immutable
class VerifiedLeaseStatus {
  final String kid;
  final String issuer;
  final String audience;
  final String subject;
  final String leaseJti;
  final String nonce;
  final LeaseStatusValue status;
  final String? reason;
  final int? stateVersion;
  final DateTime issuedAt;
  final DateTime expiresAt;

  const VerifiedLeaseStatus({
    required this.kid,
    required this.issuer,
    required this.audience,
    required this.subject,
    required this.leaseJti,
    required this.nonce,
    required this.status,
    required this.reason,
    required this.stateVersion,
    required this.issuedAt,
    required this.expiresAt,
  });
}
