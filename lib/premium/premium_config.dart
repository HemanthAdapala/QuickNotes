// lib/premium/premium_config.dart
// Configuration and pinned cryptographic keys for QuickNotes Premium backend verification

class PremiumBackendConfig {
  /// The expected issuer URL for JWS entitlement leases.
  /// Configured at build time via --dart-define=PREMIUM_ISSUER_URL=https://...
  static const String issuerUrl = String.fromEnvironment(
    'PREMIUM_ISSUER_URL',
    defaultValue: '',
  );

  /// Pinned Ed25519 public keys indexed by key ID (`kid`).
  ///
  /// Operational Rule:
  /// During a planned key rotation, the new public key ('v2' / 'prod-v2') is
  /// added here alongside the existing key before the server cutover.
  static const Map<String, String> trustedPublicKeys = {
    // Staging pinned public key (32-byte Ed25519 raw public key base64)
    'v1': 'E3XUIUC7AqNxLreAd0EnnNb7xyDlC6RZGGvPVE+Q3TU=',
    // Production pinned public key (32-byte Ed25519 raw public key base64)
    'prod-v1': '7kZXAqhx2swXaGGhY/tu4PHQLtM7zVUoMoIQpFstsoc=',
  };

  /// Approved production signing key ID (`kid`).
  static const String productionKeyId = 'prod-v1';

  /// Approved staging signing key ID (`kid`).
  static const String stagingKeyId = 'v1';

  /// Approved production issuer URL (used for validation only; never a silent
  /// fallback for [issuerUrl]).
  static const String productionIssuerUrl =
      'https://quicknotes-entitlements.hemanth1-adapala.workers.dev';

  /// Approved staging issuer URL (used for environment-specific key isolation).
  static const String stagingIssuerUrl =
      'https://quicknotes-entitlements-staging.hemanth1-adapala.workers.dev';

  /// Returns the pinned public key for [productionKeyId], if registered.
  static String? get productionPublicKey => trustedPublicKeys[productionKeyId];

  /// Returns the environment-pinned public key for [kid] strictly bound to
  /// [issuer]. Fails closed (`null`) for cross-environment key IDs and
  /// unrecognized issuers — never falls back to the combined key map.
  static String? publicKeyForIssuer({
    required String issuer,
    required String kid,
  }) {
    if (issuer == productionIssuerUrl) {
      return kid == productionKeyId ? trustedPublicKeys[productionKeyId] : null;
    }
    if (issuer == stagingIssuerUrl) {
      return kid == stagingKeyId ? trustedPublicKeys[stagingKeyId] : null;
    }
    return null;
  }

  /// Expected bundle/package identifier for lease audience verification.
  static const String expectedAudience = 'com.quicknotes.byhmnth';

  /// Expected product identifier for lifetime Premium.
  static const String expectedProductId = 'quicknotes_premium_lifetime';

  /// Entitlement lease validity duration (exactly 7 days = 604,800 seconds).
  static const Duration leaseLifetime = Duration(days: 7);

  /// Maximum acceptable clock skew tolerance for iat/nbf claims.
  static const Duration clockSkewTolerance = Duration(seconds: 60);

  /// Maximum permitted backward wall-clock step before triggering clock rollback uncertainty.
  static const Duration maxClockRollbackTolerance = Duration(minutes: 15);

  /// Whether the remote verification backend is configured for this build.
  static bool get isConfigured => issuerUrl.isNotEmpty;
}
