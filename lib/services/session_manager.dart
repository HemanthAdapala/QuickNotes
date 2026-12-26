import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/session_state.dart';
import '../models/session_type.dart';

/// Explicit reason why [SessionManager] entered [SessionState.recoveryRequired].
enum SessionRecoveryReason {
  none,
  secureStorageUnavailable,
  corruptedSessionMetadata,
}

class _SessionResilienceState {
  bool isSecureStorageAvailable = true;
  bool needsSessionRecovery = false;
  SessionRecoveryReason recoveryReason = SessionRecoveryReason.none;
}

/// SessionManager — Centralized single source of truth for session state and app launch decision-making.
class SessionManager {
  static final SessionManager _instance = SessionManager._internal();
  factory SessionManager() => _instance;
  SessionManager._internal({FlutterSecureStorage? secureStorage})
      : _secureStorage = secureStorage ?? const FlutterSecureStorage();

  /// Creates an isolated [SessionManager] instance with injected secure storage
  /// for deterministic unit testing.
  @visibleForTesting
  factory SessionManager.withDependencies({
    FlutterSecureStorage? secureStorage,
  }) {
    return SessionManager._internal(secureStorage: secureStorage);
  }

  final FlutterSecureStorage _secureStorage;

  static const String _keyOnboarding = 'has_completed_onboarding';
  static const String _keySessionType = 'session_type';
  static const String _keyActiveUserId = 'active_user_id';
  static const String _keyAccessToken = 'auth_access_token';
  static const String _keyIdToken = 'auth_id_token';
  static const String _keyEstablishedPrefix = 'session_established_';

  static final Expando<_SessionResilienceState> _resilienceByInstance =
      Expando<_SessionResilienceState>();

  _SessionResilienceState get _resilience =>
      _resilienceByInstance[this] ??= _SessionResilienceState();

  bool _isInitialized = false;
  SharedPreferences? _prefs;

  bool get isInitialized => _isInitialized;

  static bool _isValidSessionTypeString(String? raw) {
    if (raw == null || raw.isEmpty) return false;
    return SessionType.values.any((t) => t.name == raw);
  }

  String? _readStringPrefSafely(String key) {
    try {
      final value = _prefs?.getString(key);
      return value;
    } catch (_) {
      _resilience.needsSessionRecovery = true;
      _resilience.recoveryReason =
          SessionRecoveryReason.corruptedSessionMetadata;
      return null;
    }
  }

  bool _readBoolPrefSafely(String key) {
    try {
      return _prefs?.getBool(key) ?? false;
    } catch (_) {
      _resilience.needsSessionRecovery = true;
      _resilience.recoveryReason =
          SessionRecoveryReason.corruptedSessionMetadata;
      return false;
    }
  }

  Future<void> _validatePersistedSession() async {
    _resilience.isSecureStorageAvailable = true;
    _resilience.needsSessionRecovery = false;
    _resilience.recoveryReason = SessionRecoveryReason.none;

    final rawSessionType = _readStringPrefSafely(_keySessionType);
    final rawUserId = _readStringPrefSafely(_keyActiveUserId);
    // Validate onboarding type integrity (non-bool value marks corrupted metadata)
    _readBoolPrefSafely(_keyOnboarding);

    if (_resilience.needsSessionRecovery) {
      return;
    }

    final hasUserId = rawUserId != null && rawUserId.trim().isNotEmpty;
    if (rawSessionType != null && !_isValidSessionTypeString(rawSessionType)) {
      _resilience.needsSessionRecovery = true;
      _resilience.recoveryReason =
          SessionRecoveryReason.corruptedSessionMetadata;
      return;
    }
    if (hasUserId && (rawSessionType == null || rawSessionType.isEmpty)) {
      _resilience.needsSessionRecovery = true;
      _resilience.recoveryReason =
          SessionRecoveryReason.corruptedSessionMetadata;
      return;
    }

    if (hasUserId && rawSessionType != SessionType.offline.name) {
      try {
        await _secureStorage.read(key: _keyAccessToken);
        await _secureStorage.read(key: _keyIdToken);
      } catch (_) {
        // Secure storage / Keystore unavailable: preserve activeUserId and
        // sessionType in SharedPreferences so existing identity is never lost
        // or silently downgraded to offline.
        _resilience.isSecureStorageAvailable = false;
        _resilience.needsSessionRecovery = true;
        _resilience.recoveryReason =
            SessionRecoveryReason.secureStorageUnavailable;
      }
    }
  }

  Future<void> init() async {
    if (_isInitialized) return;
    _prefs = await SharedPreferences.getInstance();
    await _validatePersistedSession();
    _isInitialized = true;
  }

  /// Resets in-memory session state for cold-start automated tests.
  @visibleForTesting
  void resetForTesting() {
    _isInitialized = false;
    _prefs = null;
    _resilienceByInstance[this] = _SessionResilienceState();
  }

  // ── 1. Onboarding Flag ──────────────────────────────────────────────────
  bool get hasCompletedOnboarding {
    return _readBoolPrefSafely(_keyOnboarding);
  }

  Future<void> setOnboardingCompleted() async {
    await init();
    await _prefs?.setBool(_keyOnboarding, true);
    try {
      await _secureStorage.write(key: 'has_completed_onboarding', value: 'true');
    } catch (_) {
      _resilience.isSecureStorageAvailable = false;
    }
  }

  // ── 2. Session Classification & Getters ─────────────────────────────────
  SessionType get activeSessionType {
    final val = _readStringPrefSafely(_keySessionType);
    return SessionTypeExtension.fromValue(val);
  }

  String? get activeUserId {
    return _readStringPrefSafely(_keyActiveUserId);
  }

  String get userId => activeUserId ?? '';

  String get provider => activeSessionType.toValue();

  bool get isLoggedIn {
    return activeUserId != null && activeUserId!.isNotEmpty;
  }

  bool get isAuthenticated {
    return isLoggedIn &&
        activeSessionType != SessionType.offline &&
        !_resilience.needsSessionRecovery;
  }

  bool get isOffline {
    return isLoggedIn &&
        activeSessionType == SessionType.offline &&
        !_resilience.needsSessionRecovery;
  }

  /// Whether the active authenticated session has finished initial setup/entry
  /// and established normal app usage on this device.
  bool get hasEstablishedSession {
    final uid = activeUserId;
    if (!isAuthenticated || uid == null || uid.isEmpty) return false;
    return _readBoolPrefSafely('$_keyEstablishedPrefix$uid');
  }

  /// Persists that the active (or specified) user session has entered normal
  /// app usage, distinguishing normal restarts from unfinished first-run recovery.
  Future<void> markSessionEstablished({String? userId}) async {
    await init();
    final targetId = userId ?? activeUserId;
    if (targetId == null || targetId.isEmpty) return;
    await _prefs?.setBool('$_keyEstablishedPrefix$targetId', true);
  }

  /// Single decision maker for how Quick Notes launches.
  SessionState get currentSessionState {
    if (_resilience.needsSessionRecovery) {
      return SessionState.recoveryRequired;
    }
    if (!hasCompletedOnboarding) {
      return SessionState.firstLaunch;
    }
    if (!isLoggedIn) {
      return SessionState.noSession;
    }
    if (activeSessionType == SessionType.offline) {
      return SessionState.offline;
    }
    return SessionState.authenticated;
  }

  // ── 3. Save Session Metadata & Tokens ──────────────────────────────────
  Future<void> saveSession({
    required String userId,
    required SessionType sessionType,
    String? accessToken,
    String? idToken,
  }) async {
    await init();

    await _prefs?.setString(_keySessionType, sessionType.toValue());
    await _prefs?.setString(_keyActiveUserId, userId);

    _resilience.needsSessionRecovery = false;
    _resilience.recoveryReason = SessionRecoveryReason.none;
    _resilience.isSecureStorageAvailable = true;

    try {
      if (accessToken != null) {
        await _secureStorage.write(key: _keyAccessToken, value: accessToken);
      }
      if (idToken != null) {
        await _secureStorage.write(key: _keyIdToken, value: idToken);
      }
    } catch (_) {
      _resilience.isSecureStorageAvailable = false;
      if (sessionType != SessionType.offline) {
        _resilience.needsSessionRecovery = true;
        _resilience.recoveryReason =
            SessionRecoveryReason.secureStorageUnavailable;
      }
    }
  }

  // ── 4. Token Retrieval ─────────────────────────────────────────────────
  Future<String?> getAccessToken() async {
    try {
      final token = await _secureStorage.read(key: _keyAccessToken);
      return token;
    } catch (_) {
      _resilience.isSecureStorageAvailable = false;
      if (activeSessionType != SessionType.offline) {
        _resilience.needsSessionRecovery = true;
        _resilience.recoveryReason =
            SessionRecoveryReason.secureStorageUnavailable;
      }
      return null;
    }
  }

  Future<String?> getIdToken() async {
    try {
      final token = await _secureStorage.read(key: _keyIdToken);
      return token;
    } catch (_) {
      _resilience.isSecureStorageAvailable = false;
      if (activeSessionType != SessionType.offline) {
        _resilience.needsSessionRecovery = true;
        _resilience.recoveryReason =
            SessionRecoveryReason.secureStorageUnavailable;
      }
      return null;
    }
  }

  // ── 5. Clear Session ───────────────────────────────────────────────────
  Future<void> clearSession() async {
    await init();
    final prevUserId = activeUserId;
    if (prevUserId != null && prevUserId.isNotEmpty) {
      await _prefs?.remove('$_keyEstablishedPrefix$prevUserId');
    }
    await _prefs?.remove(_keySessionType);
    await _prefs?.remove(_keyActiveUserId);
    _resilience.needsSessionRecovery = false;
    _resilience.recoveryReason = SessionRecoveryReason.none;
    try {
      await _secureStorage.delete(key: _keyAccessToken);
      await _secureStorage.delete(key: _keyIdToken);
    } catch (_) {
      _resilience.isSecureStorageAvailable = false;
    }
  }
}

/// Resilience status getters exposed via an extension so existing test doubles
/// implementing [SessionManager] do not require boilerplate stubs.
extension SessionManagerResilience on SessionManager {
  bool get isSecureStorageAvailable =>
      SessionManager._resilienceByInstance[this]?.isSecureStorageAvailable ??
      true;

  bool get needsSessionRecovery =>
      SessionManager._resilienceByInstance[this]?.needsSessionRecovery ?? false;

  SessionRecoveryReason get recoveryReason =>
      SessionManager._resilienceByInstance[this]?.recoveryReason ??
      SessionRecoveryReason.none;
}

/// Cross-isolate session refresh helper exposed as an extension so test
/// doubles implementing [SessionManager] do not require boilerplate stubs.
extension SessionManagerReload on SessionManager {
  /// Reloads persisted session values from disk ([SharedPreferences]) so
  /// background or warm isolates never act on stale cached session identity.
  Future<void> reload() async {
    if (!identical(this, SessionManager._instance)) {
      await init();
      return;
    }
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.reload();
    await _validatePersistedSession();
    _isInitialized = true;
  }
}
