import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import '../core/avatar_registry.dart';
import '../models/current_user.dart';
import '../models/session_type.dart';
import '../models/user.dart';
import '../models/user_identity.dart';
import '../models/user_profile.dart';
import '../services/session_manager.dart';
import '../data/sqlite_profile_repository.dart';
import 'user_identity_repository.dart';

/// UserRepository — Single source of truth for loading, creating,
/// updating, and restoring the active CurrentUser domain entity.
///
/// Also acts as the coordinator between authentication and profile status.
/// Call [hasCompletedProfile] to determine whether to route to ProfileScreen
/// or HomeScreen — without needing to import ProfileRepository directly.
class UserRepository {
  static final UserRepository _instance = UserRepository._internal();
  factory UserRepository() => _instance;
  UserRepository._internal();

  CurrentUser? _currentUser;
  CurrentUser? get currentUser => _currentUser;

  static const String _userPrefix = 'user_profile_';

  /// Save or update CurrentUser
  Future<void> saveUser(CurrentUser user) async {
    _currentUser = user;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_userPrefix${user.id}', jsonEncode(user.toJson()));
  }

  /// Load user profile by ID.
  ///
  /// Clears any mismatched cached [_currentUser] immediately so switching
  /// accounts can never silently retain the previous user.
  Future<CurrentUser?> getUserById(String id) async {
    if (_currentUser != null && _currentUser!.id != id) {
      _currentUser = null;
    }
    if (_currentUser?.id == id) return _currentUser;

    final prefs = await SharedPreferences.getInstance();
    final rawJson = prefs.getString('$_userPrefix$id');
    if (rawJson != null) {
      try {
        final Map<String, dynamic> data = jsonDecode(rawJson);
        final loaded = CurrentUser.fromJson(data);
        if (loaded.id == id) {
          _currentUser = loaded;
          return _currentUser;
        }
      } catch (_) {}
    }

    return null;
  }

  /// Restore active session CurrentUser using SessionManager
  Future<CurrentUser?> restoreActiveSession() async {
    final sessionManager = SessionManager();
    await sessionManager.init();

    if (sessionManager.needsSessionRecovery || !sessionManager.isLoggedIn) {
      _currentUser = null;
      return null;
    }

    final activeId = sessionManager.activeUserId;
    if (activeId == null || activeId.isEmpty) {
      _currentUser = null;
      return null;
    }

    final user = await getUserById(activeId);
    if (user != null) {
      _currentUser = user;
      return user;
    }

    // Hydrate from authoritative SQLite tables when SharedPreferences cache misses.
    return await hydrateActiveUser(
      userId: activeId,
      sessionType: sessionManager.activeSessionType,
    );
  }

  /// Returns true if the active user has a completed Quick Notes profile.
  ///
  /// A profile is considered complete when a [UserProfile] record exists in
  /// [SqliteProfileRepository] for the current user's ID.
  ///
  /// Controllers (LoginController, SplashController) call this method and
  /// never import ProfileRepository or SqliteProfileRepository directly.
  Future<bool> hasCompletedProfile() async {
    final sessionActiveId = SessionManager().activeUserId;
    final userId = (sessionActiveId != null && sessionActiveId.isNotEmpty)
        ? sessionActiveId
        : _currentUser?.id;
    if (userId == null || userId.isEmpty) return false;
    final profile = await SqliteProfileRepository().getProfileForUser(userId);
    return profile != null;
  }

  /// Clear active user in memory
  void clearActiveUser() {
    _currentUser = null;
  }
}

/// Non-breaking account lifecycle hydration helpers for [UserRepository].
///
/// Implemented as an extension so existing test doubles using
/// `implements UserRepository` do not break.
extension UserRepositoryAccountLifecycle on UserRepository {
  static const List<String> _legacyFlatProfileKeys = [
    'profile_username',
    'profile_full_name',
    'profile_email',
    'user_email',
    'profile_avatar_path',
    'profile_image_path',
  ];

  /// Hydrates [userId] from authoritative SQLite records, per-user cache, or
  /// live provider hints, clears any stale prior user, and synchronizes flat
  /// legacy profile display keys used by frozen UI screens.
  Future<CurrentUser> hydrateActiveUser({
    required String userId,
    required SessionType sessionType,
    String? emailHint,
    String? displayNameHint,
    String? photoUrlHint,
    UserProfile? profileHint,
    bool querySqlite = true,
  }) async {
    if (currentUser != null && currentUser!.id != userId) {
      clearActiveUser();
    }

    UserProfile? profile = profileHint;
    User? dbUser;
    UserIdentity? googleIdentity;
    if (querySqlite && profile == null) {
      try {
        profile = await SqliteProfileRepository().getProfileForUser(userId);
        final identityRepo = SqliteUserIdentityRepository();
        dbUser = await identityRepo.findUserById(userId);
        googleIdentity =
            await identityRepo.findIdentityForUser(userId, 'google');
      } catch (_) {
        // Allow tests without SQLite initialization to hydrate from prefs/hints.
      }
    }

    CurrentUser? cachedUser;
    final prefs = await SharedPreferences.getInstance();
    final rawJson = prefs.getString('user_profile_$userId');
    if (rawJson != null) {
      try {
        final decoded = CurrentUser.fromJson(
            Map<String, dynamic>.from(jsonDecode(rawJson) as Map));
        if (decoded.id == userId) {
          cachedUser = decoded;
        }
      } catch (_) {}
    }

    final isOffline = sessionType == SessionType.offline;
    final resolvedEmail = _firstNonEmpty([
          profile?.email,
          cachedUser?.email,
          emailHint,
          googleIdentity?.email,
        ]) ??
        (isOffline ? 'offline@local.quicknotes' : 'user@quicknotes.app');

    final resolvedDisplayName = _firstNonEmpty([
          profile?.displayName,
          cachedUser?.displayName,
          displayNameHint,
        ]) ??
        (isOffline ? 'Guest' : 'QuickNotes User');

    final usesGooglePhoto = profile?.usesGooglePhoto ?? true;
    final rawPhotoUrl = _firstNonEmpty([
      profile?.photoUrl,
      cachedUser?.photoUrl,
      photoUrlHint,
    ]);
    final resolvedPhotoUrl = (!isOffline && usesGooglePhoto) ? rawPhotoUrl : null;

    final hydrated = CurrentUser(
      id: userId,
      email: resolvedEmail,
      displayName: resolvedDisplayName,
      photoUrl: resolvedPhotoUrl,
      sessionType: sessionType,
      isOffline: isOffline,
      createdAt: profile?.createdAt ??
          cachedUser?.createdAt ??
          dbUser?.createdAt ??
          DateTime.now(),
    );

    await saveUser(hydrated);
    await _syncLegacyFlatProfileKeys(
      prefs: prefs,
      user: hydrated,
      avatarId: profile?.avatarId,
    );
    return hydrated;
  }

  /// Clears both the in-memory [currentUser] and global legacy UI profile keys.
  Future<void> clearActiveUserAndUiCache() async {
    clearActiveUser();
    final prefs = await SharedPreferences.getInstance();
    for (final key in _legacyFlatProfileKeys) {
      await prefs.remove(key);
    }
  }

  /// Clears active user UI cache plus the per-user cached profile key.
  Future<void> clearDeletedUserCache(String userId) async {
    await clearActiveUserAndUiCache();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('user_profile_$userId');
  }

  Future<void> _syncLegacyFlatProfileKeys({
    required SharedPreferences prefs,
    required CurrentUser user,
    String? avatarId,
  }) async {
    await prefs.setString('profile_username', user.displayName);
    await prefs.setString('profile_full_name', user.displayName);

    if (!user.isOffline && user.email.isNotEmpty) {
      await prefs.setString('profile_email', user.email);
      await prefs.setString('user_email', user.email);
    } else {
      await prefs.remove('profile_email');
      await prefs.remove('user_email');
    }

    if (avatarId != null && AvatarRegistry.isValid(avatarId)) {
      final assetPath = AvatarRegistry.assetPath(avatarId);
      if (assetPath != null) {
        await prefs.setString('profile_avatar_path', assetPath);
      } else {
        await prefs.remove('profile_avatar_path');
      }
    } else {
      await prefs.remove('profile_avatar_path');
    }
    await prefs.remove('profile_image_path');
  }

  String? _firstNonEmpty(List<String?> candidates) {
    for (final value in candidates) {
      if (value != null && value.trim().isNotEmpty) {
        return value.trim();
      }
    }
    return null;
  }
}
