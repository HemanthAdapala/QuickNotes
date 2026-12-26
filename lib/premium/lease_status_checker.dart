// lib/premium/lease_status_checker.dart
// Throttled, fail-safe online status checker for POST /check-lease-status (Phase 2F.2E.4)

import 'dart:convert';
import 'dart:math';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'jws_lease.dart';
import 'jws_lease_verifier.dart';
import 'premium_config.dart';
import 'remote_purchase_verifier.dart';

/// Outcome classification returned by [LeaseStatusChecker.checkStatusIfDue].
enum LeaseStatusCheckOutcomeType {
  /// Skipped because throttle/backoff window has not elapsed or issuer is unconfigured.
  skippedThrottled,

  /// Skipped because issuer URL is empty or environment lacks pinned keys.
  skippedUnconfigured,

  /// Server returned a cryptographically verified ACTIVE status token.
  active,

  /// Server returned a cryptographically verified REVOKED status token.
  revoked,

  /// Server returned a cryptographically verified UNKNOWN status token (inconclusive).
  unknown,

  /// Network error, timeout, HTTP error, malformed payload, or invalid signature.
  failed,
}

class LeaseStatusCheckResult {
  final LeaseStatusCheckOutcomeType outcome;
  final VerifiedLeaseStatus? verifiedStatus;
  final String? errorCode;

  const LeaseStatusCheckResult({
    required this.outcome,
    this.verifiedStatus,
    this.errorCode,
  });
}

/// LeaseStatusChecker — Opportunistically checks an existing signed lease's
/// authoritative server-side status without weakening the 7-day offline lease.
///
/// Throttle policy:
/// - Verified ACTIVE or REVOKED resets failure count and schedules the next check 6 hours out.
/// - UNKNOWN, HTTP errors, timeouts, invalid signatures, and network errors apply
///   capped exponential backoff: 1h -> 2h -> 4h -> 6h (max).
/// - All scheduling state is persisted in [FlutterSecureStorage].
/// - Clock rollback protection prevents repeated requests if the device clock moves backwards.
class LeaseStatusChecker {
  static const String keyLastSuccessAtMs = 'premium_status_last_success_at_ms';
  static const String keyNextCheckAtMs = 'premium_status_next_check_at_ms';
  static const String keyFailureCount = 'premium_status_failure_count';
  static const String keyLastCheckAttemptAtMs = 'premium_status_last_attempt_at_ms';

  static const Duration successThrottleDuration = Duration(hours: 6);
  static const Duration initialFailureBackoff = Duration(hours: 1);
  static const Duration maxFailureBackoff = Duration(hours: 6);
  static const Duration requestTimeout = Duration(seconds: 8);
  static const Duration clockRollbackGuardTolerance = Duration(minutes: 5);

  final HttpTransport _transport;
  final JwsLeaseVerifier _verifier;
  final FlutterSecureStorage _secureStorage;
  final String _issuerUrl;
  String get issuerUrl => _issuerUrl;
  final Map<String, String>? _customPublicKeys;
  final DateTime Function() _nowUtc;
  final String Function() _nonceGenerator;

  LeaseStatusChecker({
    HttpTransport? transport,
    JwsLeaseVerifier? verifier,
    FlutterSecureStorage? secureStorage,
    String? issuerUrl,
    Map<String, String>? customPublicKeys,
    DateTime Function()? nowUtc,
    String Function()? nonceGenerator,
  })  : _transport = transport ?? DefaultHttpTransport(),
        _verifier = verifier ?? const JwsLeaseVerifier(),
        _secureStorage = secureStorage ?? const FlutterSecureStorage(),
        _issuerUrl = issuerUrl ?? PremiumBackendConfig.issuerUrl,
        _customPublicKeys = customPublicKeys,
        _nowUtc = nowUtc ?? (() => DateTime.now().toUtc()),
        _nonceGenerator = nonceGenerator ?? generateUuidV4;

  /// Generates a cryptographically random RFC 4122 UUIDv4 string.
  static String generateUuidV4() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant 10
    String hex(int start, int end) =>
        bytes.sublist(start, end).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
  }

  /// Calculates capped exponential backoff for consecutive failures:
  /// 1st failure -> 1h, 2nd -> 2h, 3rd -> 4h, 4th+ -> 6h (cap).
  static Duration calculateFailureBackoff(int consecutiveFailures) {
    if (consecutiveFailures <= 1) return initialFailureBackoff;
    final multiplier = 1 << min(consecutiveFailures - 1, 3);
    final candidate = Duration(hours: initialFailureBackoff.inHours * multiplier);
    return candidate > maxFailureBackoff ? maxFailureBackoff : candidate;
  }

  Future<int?> _readInt(String key) async {
    try {
      final raw = await _secureStorage.read(key: key);
      if (raw == null || raw.isEmpty) return null;
      return int.tryParse(raw);
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeInt(String key, int value) async {
    try {
      await _secureStorage.write(key: key, value: value.toString());
    } catch (_) {}
  }

  Future<void> _recordSuccess(int nowMs) async {
    await _writeInt(keyLastSuccessAtMs, nowMs);
    await _writeInt(keyLastCheckAttemptAtMs, nowMs);
    await _writeInt(keyFailureCount, 0);
    await _writeInt(keyNextCheckAtMs, nowMs + successThrottleDuration.inMilliseconds);
  }

  Future<void> _recordFailureOrInconclusive(int nowMs) async {
    final prevFailures = (await _readInt(keyFailureCount)) ?? 0;
    final nextFailures = prevFailures + 1;
    final backoff = calculateFailureBackoff(nextFailures);
    await _writeInt(keyLastCheckAttemptAtMs, nowMs);
    await _writeInt(keyFailureCount, nextFailures);
    await _writeInt(keyNextCheckAtMs, nowMs + backoff.inMilliseconds);
  }

  /// Checks authoritative status for [lease] if the throttle/backoff window has elapsed.
  ///
  /// Never throws; fails safe on every non-authoritative outcome.
  /// Never logs lease tokens, status tokens, token hashes, or nonces.
  Future<LeaseStatusCheckResult> checkStatusIfDue(JwsLease lease) async {
    if (_issuerUrl.isEmpty || lease.rawCompactToken.isEmpty) {
      return const LeaseStatusCheckResult(
        outcome: LeaseStatusCheckOutcomeType.skippedUnconfigured,
      );
    }

    final now = _nowUtc();
    final nowMs = now.millisecondsSinceEpoch;

    // 1. Throttle & clock-rollback guard
    final nextCheckAtMs = await _readInt(keyNextCheckAtMs);
    final lastAttemptAtMs = await _readInt(keyLastCheckAttemptAtMs);

    if (lastAttemptAtMs != null &&
        nowMs < lastAttemptAtMs - clockRollbackGuardTolerance.inMilliseconds) {
      // Clock moved backwards significantly — never hammer the backend.
      return const LeaseStatusCheckResult(
        outcome: LeaseStatusCheckOutcomeType.skippedThrottled,
      );
    }

    if (nextCheckAtMs != null && nowMs < nextCheckAtMs) {
      return const LeaseStatusCheckResult(
        outcome: LeaseStatusCheckOutcomeType.skippedThrottled,
      );
    }

    // 2. Dispatch POST /check-lease-status with fresh UUIDv4 nonce
    final nonce = _nonceGenerator();
    final uri = Uri.parse('$_issuerUrl/check-lease-status');
    final requestBody = jsonEncode({
      'lease_token': lease.rawCompactToken,
      'nonce': nonce,
    });

    HttpResponseData response;
    try {
      response = await _transport.post(
        url: uri,
        headers: const {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
        body: requestBody,
        timeout: requestTimeout,
      );
    } catch (_) {
      await _recordFailureOrInconclusive(nowMs);
      return const LeaseStatusCheckResult(
        outcome: LeaseStatusCheckOutcomeType.failed,
        errorCode: 'NETWORK_OR_TIMEOUT',
      );
    }

    if (response.statusCode != 200) {
      await _recordFailureOrInconclusive(nowMs);
      return LeaseStatusCheckResult(
        outcome: LeaseStatusCheckOutcomeType.failed,
        errorCode: 'HTTP_${response.statusCode}',
      );
    }

    // 3. Parse JSON response and verify signed status_token
    Map<String, dynamic> decoded;
    try {
      final dynamic raw = jsonDecode(response.body);
      if (raw is! Map<String, dynamic>) {
        await _recordFailureOrInconclusive(nowMs);
        return const LeaseStatusCheckResult(
          outcome: LeaseStatusCheckOutcomeType.failed,
          errorCode: 'MALFORMED_JSON',
        );
      }
      decoded = raw;
    } catch (_) {
      await _recordFailureOrInconclusive(nowMs);
      return const LeaseStatusCheckResult(
        outcome: LeaseStatusCheckOutcomeType.failed,
        errorCode: 'MALFORMED_JSON',
      );
    }

    final statusToken = decoded['status_token'];
    if (statusToken is! String || statusToken.isEmpty) {
      await _recordFailureOrInconclusive(nowMs);
      return const LeaseStatusCheckResult(
        outcome: LeaseStatusCheckOutcomeType.failed,
        errorCode: 'MISSING_STATUS_TOKEN',
      );
    }

    final verified = _verifier.verifyStatusToken(
      statusToken,
      expectedSubject: lease.subject,
      expectedLeaseJti: lease.jti,
      expectedNonce: nonce,
      currentTime: now,
      customPublicKeys: _customPublicKeys,
      expectedIssuer: _issuerUrl,
    );

    if (verified == null) {
      await _recordFailureOrInconclusive(nowMs);
      return const LeaseStatusCheckResult(
        outcome: LeaseStatusCheckOutcomeType.failed,
        errorCode: 'INVALID_STATUS_TOKEN',
      );
    }

    // Ensure top-level status agrees with signed status claim
    final topLevelStatus = decoded['status'];
    final expectedTopLevel = verified.status.name.toUpperCase();
    if (topLevelStatus != expectedTopLevel) {
      await _recordFailureOrInconclusive(nowMs);
      return const LeaseStatusCheckResult(
        outcome: LeaseStatusCheckOutcomeType.failed,
        errorCode: 'STATUS_CLAIM_MISMATCH',
      );
    }

    switch (verified.status) {
      case LeaseStatusValue.active:
        await _recordSuccess(nowMs);
        return LeaseStatusCheckResult(
          outcome: LeaseStatusCheckOutcomeType.active,
          verifiedStatus: verified,
        );
      case LeaseStatusValue.revoked:
        await _recordSuccess(nowMs);
        return LeaseStatusCheckResult(
          outcome: LeaseStatusCheckOutcomeType.revoked,
          verifiedStatus: verified,
        );
      case LeaseStatusValue.unknown:
        // Inconclusive: does NOT count as authoritative success.
        await _recordFailureOrInconclusive(nowMs);
        return LeaseStatusCheckResult(
          outcome: LeaseStatusCheckOutcomeType.unknown,
          verifiedStatus: verified,
        );
    }
  }
}
